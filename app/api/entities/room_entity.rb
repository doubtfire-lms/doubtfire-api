module Entities
  class RoomEntity < Grape::Entity
    expose :id, :campus_id, :building, :level, :room_code
  end
end
