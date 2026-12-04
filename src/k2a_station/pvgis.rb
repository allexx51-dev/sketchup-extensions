# frozen_string_literal: true

# Выработка массивов по PVGIS: сбор ориентаций панелей в модели, запросы к сервису,
# итог в окне, на группе массива и в CSV.

require 'json'
require 'csv'

module K2A
  module Station
    PVGIS_MONTHS = %w[янв фев мар апр май июн июл авг сен окт ноя дек].freeze

    # Панели-листья (без составных ячеек) с мировой нормалью.
    def self.leaf_panel_normals(entities, tr, out)
      entities.grep(Sketchup::ComponentInstance).each do |inst|
        next unless inst.definition.name.start_with?(PANEL_DEF_PREFIX)

        t = tr * inst.transformation
        nested = inst.definition.entities.grep(Sketchup::ComponentInstance).any? do |i|
          i.definition.name.start_with?(PANEL_DEF_PREFIX)
        end
        if nested
          leaf_panel_normals(inst.definition.entities, t, out)
        else
          z = t.zaxis
          out << [z.x, z.y, z.z]
        end
      end
      out
    end

    # Массивы с мировым преобразованием: вложенные в другие группы тоже.
    def self.each_array_with_tr(entities, tr, depth = 0, &block)
      entities.grep(Sketchup::Group).each do |grp|
        t = tr * grp.transformation
        if grp.get_attribute(ATTR_DICT, 'cfg_json')
          yield grp, t
        elsif depth < 6
          each_array_with_tr(grp.entities, t, depth + 1, &block)
        end
      end
    end

    # Плоскости для запросов: по каждому массиву — группы панелей одной ориентации.
    def self.pvgis_jobs(model, only_selected)
      north = model.shadow_info['NorthAngle'].to_f
      selected = only_selected ? selected_arrays(model) : []
      jobs = []
      each_array_with_tr(model.entities, Geom::Transformation.new) do |grp, tr|
        next if !selected.empty? && !selected.include?(grp)

        cfg = array_cfg(grp)
        next unless cfg

        power_w = cfg['powerW'].to_f
        normals = leaf_panel_normals(grp.entities, tr, [])
        StationPvgisMath.group_planes(normals, north).each do |(tilt, aspect), count|
          jobs << {
            'group' => grp,
            'name' => grp.name.to_s.empty? ? cfg['namePrefix'].to_s : grp.name.to_s,
            'mount' => cfg['mount'].to_s,
            'panels' => count,
            'kwp' => (count * power_w / 1000.0).round(3),
            'tilt' => tilt,
            'aspect' => aspect
          }
        end
      end
      jobs
    end

    def self.pvgis_mounting(mount)
      # панель у кровли охлаждается хуже; балластные и наземные — отдельно стоящие
      %w[rail_clamp block].include?(mount) ? 'building' : 'free'
    end

    def self.run_pvgis(params)
      model = Sketchup.active_model
      return unless model

      unless model.georeferenced? || model.get_attribute(ATTR_DICT, 'locationSet') == true
        UI.messagebox('Координаты объекта не заданы. Раздел 1 окна: широта, долгота — «Записать в модель».')
        return
      end
      loss = params['lossPct'].to_f
      loss = StationPvgisMath::DEFAULT_LOSS_PCT unless loss.positive? && loss < 100.0
      jobs = pvgis_jobs(model, params['onlySelected'] == true)
      if jobs.empty?
        UI.messagebox('Нет массивов панелей для расчёта (или выделенные группы — не массивы).')
        return
      end
      bad = jobs.select { |j| j['kwp'] <= 0.0 }
      unless bad.empty?
        UI.messagebox("У массива «#{bad.first['name']}» мощность панели 0 Вт — задайте мощность и разместите заново.")
        return
      end

      si = model.shadow_info
      @pvgis = { 'jobs' => jobs, 'left' => jobs.length, 'lat' => si['Latitude'].to_f,
                 'lon' => si['Longitude'].to_f, 'loss' => loss, 'requests' => [] }
      send_pvgis_status("Запрос к PVGIS: #{jobs.length} плоск. …")
      jobs.each_with_index { |job, i| pvgis_request(job, i) }
    end

    def self.pvgis_request(job, idx)
      url = StationPvgisMath.request_url(lat: @pvgis['lat'], lon: @pvgis['lon'], peak_kw: job['kwp'],
                                         tilt: job['tilt'], aspect: job['aspect'], loss_pct: @pvgis['loss'],
                                         mounting: pvgis_mounting(job['mount']))
      req = Sketchup::Http::Request.new(url, Sketchup::Http::GET)
      @pvgis['requests'] << req # ссылка держится до ответа, иначе запрос собирается сборщиком мусора
      # Пауза между запросами: лимит PVGIS — 30 в секунду с адреса
      UI.start_timer(0.1 * idx, false) do
        req.start do |_request, response|
          begin
            if response.status_code == 200
              job['result'] = StationPvgisMath.parse_pvcalc(response.body)
            else
              msg = begin
                JSON.parse(response.body)['message']
              rescue StandardError
                nil
              end
              job['error'] = "HTTP #{response.status_code}#{msg ? ": #{msg}" : ''}"
            end
          rescue StandardError => e
            job['error'] = e.message
          end
          @pvgis['left'] -= 1
          pvgis_finish if @pvgis['left'].zero?
        end
      end
    rescue StandardError => e
      job['error'] = "запрос не отправлен: #{e.message}"
      @pvgis['left'] -= 1
      pvgis_finish if @pvgis['left'].zero?
    end

    def self.pvgis_finish
      jobs = @pvgis['jobs']
      model = Sketchup.active_model
      stamp = Time.now.strftime('%Y-%m-%d %H:%M')
      by_group = jobs.group_by { |j| j['group'] }
      model.start_operation('Выработка PVGIS', true)
      by_group.each do |grp, list|
        next unless grp.valid?

        ok = list.select { |j| j['result'] }
        data = {
          'date' => stamp, 'lat' => @pvgis['lat'], 'lon' => @pvgis['lon'], 'lossPct' => @pvgis['loss'],
          'kwp' => list.sum { |j| j['kwp'] }.round(3),
          'year' => ok.sum { |j| j['result']['year'] }.round(0),
          'monthly' => (0..11).map { |m| ok.sum { |j| j['result']['monthly'][m] }.round(0) },
          'complete' => ok.length == list.length
        }
        grp.set_attribute(ATTR_DICT, 'pvgis_json', JSON.generate(data))
      end
      model.commit_operation
      @pvgis_last = pvgis_summary(jobs, stamp)
      @dialog.execute_script("window.updatePvgis(#{JSON.generate(@pvgis_last)});") if @dialog && @dialog.visible?
      @pvgis['requests'].clear
    end

    def self.pvgis_summary(jobs, stamp)
      ok = jobs.select { |j| j['result'] }
      rows = jobs.map do |j|
        r = j['result']
        {
          'name' => j['name'], 'panels' => j['panels'], 'kwp' => j['kwp'],
          'tilt' => j['tilt'], 'aspect' => j['aspect'],
          'year' => r ? r['year'].round(0) : nil,
          'specific' => r && j['kwp'].positive? ? (r['year'] / j['kwp']).round(0) : nil,
          'error' => j['error']
        }
      end
      kwp = jobs.sum { |j| j['kwp'] }
      year = ok.sum { |j| j['result']['year'] }
      {
        'date' => stamp, 'lat' => @pvgis['lat'].round(5), 'lon' => @pvgis['lon'].round(5),
        'lossPct' => @pvgis['loss'], 'db' => ok.map { |j| j['result']['db'] }.reject(&:empty?).uniq.join(', '),
        'rows' => rows, 'kwp' => kwp.round(2), 'year' => year.round(0),
        'specific' => kwp.positive? && ok.length == jobs.length ? (year / kwp).round(0) : nil,
        'monthly' => (0..11).map { |m| ok.sum { |j| j['result']['monthly'][m] }.round(0) },
        'errors' => jobs.count { |j| j['error'] }
      }
    end

    def self.send_pvgis_status(text)
      return unless @dialog && @dialog.visible?

      @dialog.execute_script("window.pvgisStatus(#{JSON.generate(text)});")
    end

    def self.export_pvgis_csv
      s = @pvgis_last
      unless s
        UI.messagebox('Сначала выполните расчёт выработки PVGIS.')
        return
      end
      model = Sketchup.active_model
      base_name = model && !model.path.empty? ? File.basename(model.path, '.skp') : 'solar_project'
      save_path = UI.savepanel('Сохранить выработку PVGIS (CSV)', '', "#{base_name}_pvgis.csv")
      return unless save_path

      File.open(save_path, 'wb:UTF-8') do |file|
        file.write("﻿")
        csv = CSV.new(file, col_sep: ';')
        csv << ['Выработка по PVGIS 5.3', s['date'], "широта #{s['lat']}", "долгота #{s['lon']}",
                "потери #{s['lossPct']} %", s['db']]
        csv << ['Массив', 'Панелей', 'кВт пик', 'Наклон, °', 'Азимут PVGIS, °', 'кВт·ч/год', 'кВт·ч/кВт пик', 'Ошибка']
        s['rows'].each do |r|
          csv << [r['name'], r['panels'], r['kwp'], r['tilt'], r['aspect'], r['year'], r['specific'], r['error']]
        end
        csv << ['Итого', '', s['kwp'], '', '', s['year'], s['specific']]
        csv << []
        csv << ['Месяц', *PVGIS_MONTHS]
        csv << ['кВт·ч', *s['monthly']]
      end
    end
  end
end
