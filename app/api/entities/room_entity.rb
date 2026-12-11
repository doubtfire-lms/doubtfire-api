module Entities
  class RoomEntity < Grape::Entity
    expose :id, :room_code, :building_floor_id, :loc_code
    expose :room_layout, as: :layout, using: RoomLayoutEntity, if: :include_layout
  end
end
