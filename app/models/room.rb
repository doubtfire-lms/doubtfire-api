class Room < ApplicationRecord
  belongs_to :campus
  has_one :room_layout, dependent: :destroy

  normalizes :building, :level, :room_code, with: ->(value) { value.strip }
  validates :building, presence: true, length: { maximum: 100 }
  validates :level, presence: true, length: { maximum: 50 }
  validates :room_code, presence: true, length: { maximum: 255 }, uniqueness: { scope: [:campus_id, :building, :level] }
end
