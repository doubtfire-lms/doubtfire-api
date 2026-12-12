class FloorPlanLayer < ApplicationRecord
  belongs_to :building_floor

  normalizes :name, with: ->(value) { value.strip }
  validates :file_key, presence: true
  validates :name, presence: true, length: { maximum: 255 }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, uniqueness: { scope: :building_floor_id }
  validates :rotation, numericality: { only_integer: true, in: -360..360 }
  validates :scale, numericality: { in: 0.01..20 }
  validates :offset_x, :offset_y, numericality: { in: -10..10 }
  validates :opacity, numericality: { in: 0..1 }

  after_destroy_commit { RoomPlanImage.delete(file_key) }
end
