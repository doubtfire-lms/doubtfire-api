module Entities
  class BuildingEntity < Grape::Entity
    expose :id, :code, :full_name, :address_line1, :address_line2

    expose :campus_name, if: :include_floors do |building|
      building.campus.name
    end

    expose :floors, using: BuildingFloorEntity, if: :include_floors do |building|
      building.building_floors.order(:level, :code)
    end
  end
end
