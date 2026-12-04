# frozen_string_literal: true

# Выработка по PVGIS: ориентация панели, адрес запроса, разбор ответа.
# Чистый Ruby, без обращений к SketchUp API — проверяется отдельно от SketchUp.
# PVGIS — сервис Объединённого исследовательского центра (JRC) Еврокомиссии,
# https://re.jrc.ec.europa.eu, версия 5.3.

require 'json'

module K2A
  module StationPvgisMath
    DEG = Math::PI / 180.0
    API_URL = 'https://re.jrc.ec.europa.eu/api/v5_3/PVcalc'
    DEFAULT_LOSS_PCT = 14.0

    # Наклон от горизонта и азимут по правилам PVGIS для нормали панели.
    # normal — [x, y, z] в координатах модели; north_angle_deg — NorthAngle модели
    # (по часовой стрелке от оси Y).
    # aspect PVGIS: 0 — юг, 90 — запад, −90 — восток, ±180 — север.
    def self.tilt_aspect(normal, north_angle_deg)
      x, y, z = normal
      len = Math.sqrt(x * x + y * y + z * z)
      return [0.0, 0.0] if len < 1e-9

      x /= len
      y /= len
      z /= len
      if z < 0.0 # нормаль вниз — панель перевёрнута, берём лицевую сторону
        x = -x
        y = -y
        z = -z
      end
      tilt = Math.acos([[z, 1.0].min, -1.0].max) / DEG
      return [tilt, 0.0] if tilt < 0.5

      a = north_angle_deg * DEG
      nx = Math.sin(a)
      ny = Math.cos(a)
      ex = ny
      ey = -nx
      az_from_north = Math.atan2(x * ex + y * ey, x * nx + y * ny) / DEG # 0 — север, 90 — восток
      aspect = az_from_north - 180.0
      aspect += 360.0 while aspect <= -180.0
      aspect -= 360.0 while aspect > 180.0
      [tilt, aspect]
    end

    # mounting: 'building' — панель у кровли (хуже охлаждение), 'free' — отдельно стоящая.
    def self.request_url(lat:, lon:, peak_kw:, tilt:, aspect:, loss_pct: DEFAULT_LOSS_PCT, mounting: 'free')
      params = {
        'lat' => format('%.5f', lat),
        'lon' => format('%.5f', lon),
        'peakpower' => format('%.3f', peak_kw),
        'loss' => format('%.1f', loss_pct),
        'angle' => format('%.1f', tilt),
        'aspect' => format('%.1f', aspect),
        'mountingplace' => mounting == 'building' ? 'building' : 'free',
        'pvtechchoice' => 'crystSi',
        'outputformat' => 'json'
      }
      "#{API_URL}?#{params.map { |k, v| "#{k}=#{v}" }.join('&')}"
    end

    # Ответ PVcalc → { 'monthly' => [12 чисел кВт·ч], 'year' => кВт·ч, 'db' => база излучения }.
    # Бросает ArgumentError с текстом ошибки PVGIS, если ответ не тот.
    def self.parse_pvcalc(body)
      data = JSON.parse(body)
      raise ArgumentError, data['message'].to_s if data.is_a?(Hash) && data['message'] && !data['outputs']

      out = data.fetch('outputs')
      monthly = Array.new(12, 0.0)
      (out.dig('monthly', 'fixed') || []).each do |m|
        i = m['month'].to_i - 1
        monthly[i] = m['E_m'].to_f if i.between?(0, 11)
      end
      year = out.dig('totals', 'fixed', 'E_y')
      raise ArgumentError, 'в ответе PVGIS нет годовой выработки' if year.nil? && monthly.sum.zero?

      year = year.nil? ? monthly.sum : year.to_f
      db = data.dig('inputs', 'meteo_data', 'radiation_db').to_s
      { 'monthly' => monthly, 'year' => year, 'db' => db }
    rescue JSON::ParserError, KeyError, NoMethodError => e
      raise ArgumentError, "ответ PVGIS не разобран: #{e.message}"
    end

    # Группы панелей одной ориентации: ключ — наклон и азимут, округлённые до градуса.
    def self.group_planes(normals, north_angle_deg)
      planes = Hash.new(0)
      normals.each do |n|
        t, a = tilt_aspect(n, north_angle_deg)
        planes[[t.round, t.round.zero? ? 0 : a.round]] += 1
      end
      planes
    end
  end
end
