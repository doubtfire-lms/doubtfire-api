module Entities
  class RoomLayoutEntity < Grape::Entity
    expose :id, :unit_id, :name, :created_by_id
    expose :room, using: RoomEntity
    expose :room_tables, as: :tables, using: RoomTableEntity, if: :detail
    expose :floor_plan_url, if: :detail do |layout|
      "/api/units/#{layout.unit_id}/room_layouts/#{layout.id}/floor_plan"
    end
  end
end
