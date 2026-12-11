module Entities
  class BuildingFloorEntity < Grape::Entity
    expose :id, :code, :display_name, :level
    expose :floor_plan_layers, as: :layers, using: FloorPlanLayerEntity, if: :include_contents

    expose :rooms, using: RoomEntity, if: :include_contents do |floor|
      floor.rooms.includes(room_layouts: :room_mask_points).order(:room_code)
    end
  end
end
