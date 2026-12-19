class BuildingFloor < ApplicationRecord
  class PlanInUse < StandardError; end

  belongs_to :building
  has_many :rooms, dependent: :restrict_with_exception
  has_many :floor_plan_layers, -> { order(:position) }, inverse_of: :building_floor, dependent: :destroy

  normalizes :code, :display_name, with: ->(value) { value.strip }
  validates :code, presence: true, length: { maximum: 50 }, uniqueness: { scope: :building_id }
  validates :display_name, presence: true, length: { maximum: 255 }
  validates :level, numericality: { only_integer: true }

  def location_label
    "Floor #{code.match?(/\A\d+\z/) ? code.to_i : code}"
  end

  def add_plan_layer!(name:, upload:)
    RoomPlanImage.with_upload(upload, 'floor-plans') do |file_key|
      with_lock do
        position = (floor_plan_layers.maximum(:position) || -1) + 1
        floor_plan_layers.create!(name: name, file_key: file_key, position: position)
      end
    end
  end

  def remove_plan_layer!(id)
    with_lock do
      layer = floor_plan_layers.find(id)
      if floor_plan_layers.one? && RoomLayout.where(room: rooms, source: 'floor').exists?
        raise PlanInUse, 'Rooms still use this floor plan. Change their plans before removing its last layer.'
      end

      layer.destroy!
    end
  end
end
