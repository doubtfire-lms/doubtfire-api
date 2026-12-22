class RoomMaskPoint < ApplicationRecord
  belongs_to :room_layout

  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :x, :y, numericality: { in: 0..1 }
end
