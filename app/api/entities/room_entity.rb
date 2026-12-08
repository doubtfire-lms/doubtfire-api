module Entities
  class RoomEntity < Grape::Entity
    expose :id, :room_code, :building_floor_id, :loc_code
    expose :layout_kind, if: :include_layout_kind
    expose(:campus_id) { |room| room.building_floor.building.campus_id }
    expose(:building) { |room| room.building_floor.building.code }
    expose(:building_name) { |room| room.building_floor.building.full_name }
    expose(:level) { |room| room.building_floor.code }
  end
end
