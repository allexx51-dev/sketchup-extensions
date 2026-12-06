# frozen_string_literal: true

# Затенение: положения солнца за год и вес каждого положения.
# Чистый Ruby, без обращений к SketchUp API — проверяется отдельно от SketchUp.
#
# Модель:
# - 12 расчётных дней (15-е число месяца), солнечное время с 4:30 до 19:30 через час;
# - вес положения = дней в месяце × прямое излучение ясного неба (Мейнел, воздушная масса
#   по Кастену–Янгу) × косинус угла падения на панель;
# - доля затенения панели = сумма весов затенённых точек / сумма всех весов.
# Это доля ПРЯМОГО излучения, закрытого предметами модели. Облачность и рассеянное
# излучение не моделируются: поправка к выработке — через долю прямого излучения.

require_relative 'solar_math'

module K2A
  module StationShadingMath
    DEG = Math::PI / 180.0
    DAYS = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze
    MID_DAY = [15, 46, 74, 105, 135, 166, 196, 227, 258, 288, 319, 349].freeze
    HOURS = (0..15).map { |i| 4.5 + i }.freeze

    def self.declination_deg(day_of_year)
      23.44 * Math.sin(2.0 * Math::PI * (284 + day_of_year) / 365.0)
    end

    # Прямое излучение ясного неба, Вт/м², по высоте солнца.
    def self.dni_clear(elev_deg)
      return 0.0 if elev_deg <= 0.0

      am = 1.0 / (Math.sin(elev_deg * DEG) + 0.50572 * (elev_deg + 6.07995)**-1.6364)
      1353.0 * 0.7**(am**0.678)
    end

    # Положения солнца над горизонтом: [{ 'month' =>, 'hour' =>, 'vec' => [x,y,z] модели, 'w' => вес без угла падения }].
    def self.sun_samples(lat_deg, north_angle_deg)
      north = StationSolarMath.north_xy(north_angle_deg)
      list = []
      12.times do |m|
        decl = declination_deg(MID_DAY[m])
        HOURS.each do |h|
          enu = StationSolarMath.sun_enu(lat_deg, decl, (h - 12.0) * 15.0)
          next if enu[2] <= 0.0

          elev = Math.asin([enu[2], 1.0].min) / DEG
          w = DAYS[m] * dni_clear(elev)
          next if w <= 0.0

          list << { 'month' => m + 1, 'hour' => h, 'vec' => StationSolarMath.enu_to_model(enu, north), 'w' => w }
        end
      end
      list
    end

    # Веса положений солнца для панели с нормалью normal ([x,y,z], единичная):
    # [[индекс положения, вес], ...] только для солнца перед лицевой стороной.
    def self.plane_weights(normal, samples)
      out = []
      samples.each_with_index do |s, i|
        c = StationSolarMath.dot(s['vec'], normal)
        out << [i, s['w'] * c] if c > 0.0
      end
      out
    end

    # Класс раскраски по доле затенения прямого излучения, %.
    BANDS = [[2.0, 0], [5.0, 1], [10.0, 2], [20.0, 3]].freeze
    def self.band(loss_pct)
      BANDS.each { |lim, idx| return idx if loss_pct < lim }
      4
    end

    # Поправка к выработке: прямое излучение составляет beam_share от всего на плоскости,
    # затенено loss_pct % прямого.
    def self.yield_factor(loss_pct, beam_share_pct)
      1.0 - beam_share_pct / 100.0 * loss_pct / 100.0
    end
  end
end
