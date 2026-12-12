class RoomTable < ApplicationRecord
  belongs_to :room_layout
  has_many :tutorial_session_tables, dependent: :nullify

  normalizes :label, with: ->(value) { value.strip }
  validates :label, presence: true, length: { maximum: 255 }, uniqueness: { scope: :room_layout_id }
  validates :x, :y, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
end
