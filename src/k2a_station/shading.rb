# frozen_string_literal: true

# Затенение по каждой панели: лучи к солнцу из точек на лицевой стороне панели,
# по положениям солнца за год (StationShadingMath). Раскраска — отдельная группа
# «PV_Затенение» поверх панелей, сами панели не меняются.

require 'json'
require 'csv'

module K2A
  module Station
    SHADE_GROUP = 'PV_Затенение'
    SHADE_TAG = 'PV_Затенение'
    SHADE_LIFT_MM = 15.0 # раскраска над лицевой стороной панели
    RAY_LIFT_MM = 5.0    # точка луча над лицевой стороной: луч не упирается в свою панель
    SHADE_BATCH = 4      # панелей за один шаг таймера: окно и SketchUp не замирают
    SHADE_COLORS = [[34, 197, 94], [163, 230, 53], [250, 204, 21], [249, 115, 22], [220, 38, 38]].freeze
    SHADE_BAND_NAMES = ['до 2 %', '2–5 %', '5–10 %', '10–20 %', '20 % и больше'].freeze

    # Панели-листья с мировым преобразованием и размерами определения.
    def self.leaf_panels(entities, tr, out)
      entities.grep(Sketchup::ComponentInstance).each do |inst|
        next unless inst.definition.name.start_with?(PANEL_DEF_PREFIX)

        t = tr * inst.transformation
        nested = inst.definition.entities.grep(Sketchup::ComponentInstance).any? do |i|
          i.definition.name.start_with?(PANEL_DEF_PREFIX)
        end
        if nested
          leaf_panels(inst.definition.entities, t, out)
        else
          bb = inst.definition.bounds
          out << { tr: t, w: bb.width, h: bb.height, t: bb.depth }
        end
      end
      out
    end

    def self.clear_shading_overlay(model)
      model.entities.grep(Sketchup::Group).select { |g| g.name == SHADE_GROUP }.each(&:erase!)
    end

    def self.run_shading(params)
      model = Sketchup.active_model
      return unless model
      if @shade && @shade[:running]
        UI.messagebox('Расчёт затенения уже идёт.')
        return
      end

      unless model.georeferenced? || model.get_attribute(ATTR_DICT, 'locationSet') == true
        UI.messagebox('Координаты объекта не заданы. Раздел 1 окна: широта, долгота — «Записать в модель».')
        return
      end
      k = params['pointsPerSide'].to_i.clamp(2, 5)
      beam = params['beamSharePct'].to_f
      beam = 60.0 unless beam.positive? && beam <= 100.0
      selected = params['onlySelected'] == true ? selected_arrays(model) : []

      arrays = []
      each_array_with_tr(model.entities, Geom::Transformation.new) do |grp, tr|
        next if !selected.empty? && !selected.include?(grp)

        panels = leaf_panels(grp.entities, tr, [])
        arrays << { group: grp, name: grp.name.to_s, panels: panels } unless panels.empty?
      end
      if arrays.empty?
        UI.messagebox('Нет массивов панелей для расчёта (или выделенные группы — не массивы).')
        return
      end

      si = model.shadow_info
      samples = StationShadingMath.sun_samples(si['Latitude'].to_f, si['NorthAngle'].to_f)
      # прежняя раскраска не должна заслонять солнце
      model.start_operation('Затенение: убрать раскраску', true)
      clear_shading_overlay(model)
      model.commit_operation

      queue = arrays.flat_map { |a| a[:panels].map { |pn| [a, pn] } }
      @shade = { running: true, model: model, arrays: arrays, queue: queue, done: 0, total: queue.length,
                 samples: samples, k: k, beam: beam, started: Time.now }
      send_shading_status("Затенение: 0 из #{queue.length} панелей…")
      shading_step
    end

    def self.shading_step
      st = @shade
      batch = st[:queue].shift(SHADE_BATCH)
      batch.each do |arr, pn|
        pn[:loss] = panel_shading_loss(st[:model], pn, st[:samples], st[:k])
        st[:done] += 1
      end
      if st[:queue].empty?
        shading_finish
      else
        Sketchup.status_text = "Затенение: #{st[:done]} из #{st[:total]} панелей"
        send_shading_status("Затенение: #{st[:done]} из #{st[:total]} панелей…") if (st[:done] % 20).zero?
        UI.start_timer(0, false) { shading_step }
      end
    rescue StandardError => e
      st[:running] = false
      UI.messagebox("Ошибка расчёта затенения: #{e.message}")
    end

    # Доля прямого излучения за год, закрытая предметами модели, % (по точкам k × k).
    def self.panel_shading_loss(model, pn, samples, k)
      tr = pn[:tr]
      normal = tr.zaxis
      normal.normalize!
      weights = StationShadingMath.plane_weights([normal.x, normal.y, normal.z], samples)
      return 0.0 if weights.empty?

      pts = []
      k.times do |i|
        k.times do |j|
          local = Geom::Point3d.new(pn[:w] * (i + 0.5) / k, pn[:h] * (j + 0.5) / k, pn[:t])
          pt = local.transform(tr)
          pts << pt.offset(normal, RAY_LIFT_MM.mm)
        end
      end
      total = 0.0
      blocked = 0.0
      weights.each do |idx, w|
        v = samples[idx]['vec']
        dir = Geom::Vector3d.new(v[0], v[1], v[2])
        hits = pts.count { |pt| model.raytest([pt, dir], true) }
        total += w
        blocked += w * hits / pts.length.to_f
      end
      total.positive? ? 100.0 * blocked / total : 0.0
    end

    def self.shading_finish
      st = @shade
      model = st[:model]
      model.start_operation('Затенение панелей', true)
      draw_shading_overlay(model, st[:arrays])
      rows = st[:arrays].map do |a|
        losses = a[:panels].map { |pn| pn[:loss] }
        avg = losses.sum / losses.length
        row = {
          'name' => a[:name], 'panels' => losses.length, 'avg' => avg.round(1), 'max' => losses.max.round(1),
          'over5' => losses.count { |x| x >= 5.0 }, 'pvgisYear' => nil, 'yearShaded' => nil
        }
        pv = a[:group].get_attribute(ATTR_DICT, 'pvgis_json')
        if pv
          y = JSON.parse(pv)['year'].to_f
          row['pvgisYear'] = y.round(0)
          row['yearShaded'] = (y * StationShadingMath.yield_factor(avg, st[:beam])).round(0)
        end
        a[:group].set_attribute(ATTR_DICT, 'shading_json', JSON.generate(
          'date' => Time.now.strftime('%Y-%m-%d %H:%M'), 'k' => st[:k], 'beamSharePct' => st[:beam],
          'avg' => row['avg'], 'max' => row['max'], 'panels' => losses.map { |x| x.round(1) }
        ))
        row
      end
      model.commit_operation
      secs = (Time.now - st[:started]).round
      @shade_last = {
        'date' => Time.now.strftime('%Y-%m-%d %H:%M'), 'k' => st[:k], 'beam' => st[:beam], 'secs' => secs,
        'rows' => rows, 'bands' => SHADE_BAND_NAMES,
        'panels' => st[:arrays].flat_map do |a|
          a[:panels].each_with_index.map do |pn, i|
            c = Geom::Point3d.new(pn[:w] / 2.0, pn[:h] / 2.0, pn[:t]).transform(pn[:tr])
            { 'array' => a[:name], 'n' => i + 1, 'loss' => pn[:loss].round(1),
              'x' => c.x.to_mm.round, 'y' => c.y.to_mm.round, 'z' => c.z.to_mm.round }
          end
        end
      }
      st[:running] = false
      Sketchup.status_text = "Затенение рассчитано за #{secs} с"
      return unless @dialog && @dialog.visible?

      summary = @shade_last.reject { |key, _| key == 'panels' }
      @dialog.execute_script("window.updateShading(#{JSON.generate(summary)});")
    end

    def self.draw_shading_overlay(model, arrays)
      tag = model.layers[SHADE_TAG] || model.layers.add(SHADE_TAG)
      mats = SHADE_COLORS.each_with_index.map do |rgb, i|
        m = get_or_create_material(model, "PV_Затенение_#{i}", rgb)
        m.alpha = 0.85
        m
      end
      grp = model.entities.add_group
      grp.name = SHADE_GROUP
      grp.layer = tag
      arrays.each do |a|
        a[:panels].each do |pn|
          tr = pn[:tr]
          normal = tr.zaxis
          normal.normalize!
          corners = [[0, 0], [pn[:w], 0], [pn[:w], pn[:h]], [0, pn[:h]]].map do |x, y|
            Geom::Point3d.new(x, y, pn[:t]).transform(tr).offset(normal, SHADE_LIFT_MM.mm)
          end
          face = grp.entities.add_face(corners)
          next unless face

          face.reverse! if face.normal.dot(normal) < 0
          mat = mats[StationShadingMath.band(pn[:loss])]
          face.material = mat
          face.back_material = mat
        end
      end
    end

    def self.clear_shading
      model = Sketchup.active_model
      return unless model

      model.start_operation('Затенение: убрать раскраску', true)
      clear_shading_overlay(model)
      model.commit_operation
    end

    def self.send_shading_status(text)
      return unless @dialog && @dialog.visible?

      @dialog.execute_script("window.shadingStatus(#{JSON.generate(text)});")
    end

    def self.export_shading_csv
      s = @shade_last
      unless s
        UI.messagebox('Сначала выполните расчёт затенения.')
        return
      end
      model = Sketchup.active_model
      base_name = model && !model.path.empty? ? File.basename(model.path, '.skp') : 'solar_project'
      save_path = UI.savepanel('Сохранить затенение (CSV)', '', "#{base_name}_zatenenie.csv")
      return unless save_path

      File.open(save_path, 'wb:UTF-8') do |file|
        file.write("﻿")
        csv = CSV.new(file, col_sep: ';')
        csv << ['Затенение прямого излучения за год', s['date'], "точек на панель #{s['k']}×#{s['k']}",
                "доля прямого излучения #{s['beam']} %"]
        csv << ['Массив', 'Панелей', 'Среднее, %', 'Максимум, %', 'Панелей ≥ 5 %', 'PVGIS, кВт·ч/год', 'С затенением, кВт·ч/год']
        s['rows'].each do |r|
          csv << [r['name'], r['panels'], r['avg'], r['max'], r['over5'], r['pvgisYear'], r['yearShaded']]
        end
        csv << []
        csv << ['Массив', '№ панели', 'Затенение, %', 'X центра, мм', 'Y центра, мм', 'Z центра, мм']
        s['panels'].each { |p| csv << [p['array'], p['n'], p['loss'], p['x'], p['y'], p['z']] }
      end
    end
  end
end
