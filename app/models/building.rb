class Building < ApplicationRecord
  belongs_to :campus
  has_many :building_floors, dependent: :restrict_with_exception

  normalizes :code, :full_name, with: ->(value) { value.strip }
  validates :code, presence: true, length: { maximum: 100 }, uniqueness: { scope: :campus_id }
  validates :address_line1, :address_line2, length: { maximum: 255 }, allow_nil: true
  validates :full_name, presence: true, length: { maximum: 255 }

  def find_or_create_floor!(level)
    building_floors.find_or_create_by!(code: level.strip) do |floor|
      floor.display_name = floor.code
    end
  end
end
