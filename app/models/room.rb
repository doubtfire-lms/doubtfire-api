class Room < ApplicationRecord
  belongs_to :building_floor
  has_one :building, through: :building_floor
  has_one :campus, through: :building
  has_one :room_layout, dependent: :destroy
  has_many :tutorials, dependent: :restrict_with_exception

  normalizes :room_code, with: ->(value) { value.strip }
  validates :loc_code, length: { maximum: 255 }, allow_nil: true
  validates :room_code, presence: true, length: { maximum: 255 }, uniqueness: { scope: :building_floor_id }
end
