# frozen_string_literal: true

require 'sketchup.rb'
require 'extensions.rb'

module K2A
  module Station
    unless file_loaded?(__FILE__)
      ex = SketchupExtension.new('K2A Солнечная станция', 'k2a_station/main')
      ex.description = 'Солнечная станция в модели: расстановка панелей с обходом препятствий и зазором рядов по солнцу, крепёж RUDNIK со спецификацией и стоимостью; дальше — выработка PVGIS, затенение, стринги и DC, ветровая нагрузка по ДБН.'
      ex.version     = '0.3.0'
      ex.creator     = 'Алексей (allexx51-dev)'
      ex.copyright   = '© 2026 allexx51-dev · MIT'
      Sketchup.register_extension(ex, true)
      file_loaded(__FILE__)
    end
  end
end
