module Entities
  class RoomLayoutEntity < Grape::Entity
    expose :id, :source, :rotation
    expose :lock_version, unless: :session_layout
    expose(:scale) { |layout| layout.scale.to_f }
    expose(:mask_points) { |layout| layout.room_mask_points.map { |point| { x: point.x.to_f, y: point.y.to_f } } }
    expose :room_tables, as: :tables, using: RoomTableEntity, unless: :session_layout
    expose :layers, using: FloorPlanLayerEntity, if: :session_layout do |layout|
      layout.source == 'floor' ? layout.room.building_floor.floor_plan_layers : []
    end
  end
end
