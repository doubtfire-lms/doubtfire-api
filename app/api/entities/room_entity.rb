module Entities
  class RoomEntity < Grape::Entity
    expose :id, :room_code, :name, :active, :building_floor_id, :loc_code
    with_options(if: :include_location_label) do
      expose :display_code
      expose(:building_code) { |room| room.building_floor.building.code }
      expose(:building_name) { |room| room.building_floor.building.full_name }
      expose(:floor_code) { |room| room.building_floor.code }
      expose(:floor_label) { |room| room.building_floor.location_label }
      expose :location_label do |room|
        floor = room.building_floor
        building = floor.building
        building_label = [building.code, building.full_name].uniq.join(' · ')
        [building_label, floor.location_label, room.display_code].join(' · ').truncate(255)
      end
    end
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
