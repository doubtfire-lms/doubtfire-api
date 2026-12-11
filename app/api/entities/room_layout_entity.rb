module Entities
  class RoomLayoutEntity < Grape::Entity
    expose :id, :source, :lock_version, :rotation
    expose(:scale) { |layout| layout.scale.to_f }
    expose(:mask_points) { |layout| layout.room_mask_points.map { |point| { x: point.x.to_f, y: point.y.to_f } } }
    expose :room_tables, as: :tables, using: RoomTableEntity
  end
end
