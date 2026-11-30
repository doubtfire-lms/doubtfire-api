class Room < ApplicationRecord
  belongs_to :campus
  has_many :room_layouts, dependent: :restrict_with_exception

  normalizes :room_code, with: ->(value) { value.strip }
  validates :room_code, presence: true, length: { maximum: 255 }, uniqueness: { scope: :campus_id }
end
