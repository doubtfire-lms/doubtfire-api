module Entities
  class RoomEntity < Grape::Entity
    expose :id, :campus_id, :room_code
  end
end
