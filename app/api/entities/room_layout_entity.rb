module Entities
  class RoomLayoutEntity < Grape::Entity
    expose :id, :room_id, :created_by_id, :geometry
    expose :room_tables, as: :tables, using: RoomTableEntity
  end
end
