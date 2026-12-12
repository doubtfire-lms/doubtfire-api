module Entities
  class RoomEntity < Grape::Entity
    expose :id, :room_code, :name, :building_floor_id, :loc_code
    expose :floor_outline, if: :include_contents do |room|
      floor_layout = room.room_layouts.find { |layout| layout.source == 'floor' }
      Array(floor_layout&.room_mask_points).map { |point| { x: point.x.to_f, y: point.y.to_f } }
    end
    expose :has_room_image, if: :include_contents do |room|
      room.room_layouts.any? { |layout| layout.source == 'image' }
    end
    expose :active_room_layout, as: :layout, using: RoomLayoutEntity, if: :include_layout
    expose :room_layouts, as: :layouts, using: RoomLayoutEntity, if: :include_layout
  end
end
