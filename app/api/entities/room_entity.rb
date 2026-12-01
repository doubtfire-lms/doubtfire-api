module Entities
  class RoomEntity < Grape::Entity
    expose :id, :room_code, :building_floor_id, :loc_code
    expose(:campus_id) { |room| room.building_floor.building.campus_id }
    expose(:building) { |room| room.building_floor.building.code }
    expose(:level) { |room| room.building_floor.code }
  end
end
