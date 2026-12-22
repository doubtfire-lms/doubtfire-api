class Room < ApplicationRecord
  belongs_to :building_floor
  has_one :building, through: :building_floor
  has_one :campus, through: :building
  belongs_to :active_room_layout, class_name: 'RoomLayout', optional: true
  has_many :room_layouts, inverse_of: :room, dependent: :destroy
  has_many :tutorials, dependent: :restrict_with_exception
  has_many :tutorial_sessions, dependent: :nullify

  normalizes :room_code, with: ->(value) { value.strip }
  normalizes :name, with: ->(value) { value.strip.presence }
  validates :loc_code, :name, length: { maximum: 255 }, allow_nil: true
  validates :room_code, presence: true, length: { maximum: 255 }, uniqueness: { scope: :building_floor_id }
  validates :active, inclusion: { in: [true, false] }
  validate :active_layout_belongs_to_room, if: :will_save_change_to_active_room_layout_id?

  def display_code
    name&.end_with?(" #{room_code}") ? name : room_code
  end

  private

  def active_layout_belongs_to_room
    return if active_room_layout_id.nil? || active_room_layout&.room_id == id

    errors.add(:active_room_layout, 'must belong to this room')
  end
end
