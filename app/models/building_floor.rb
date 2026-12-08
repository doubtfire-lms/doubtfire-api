class BuildingFloor < ApplicationRecord
  belongs_to :building
  has_many :rooms, dependent: :restrict_with_exception
  has_many :floor_plan_layers, -> { order(:position) }, inverse_of: :building_floor, dependent: :destroy

  normalizes :code, :display_name, with: ->(value) { value.strip }
  validates :code, presence: true, length: { maximum: 50 }, uniqueness: { scope: :building_id }
  validates :display_name, presence: true, length: { maximum: 255 }
end
