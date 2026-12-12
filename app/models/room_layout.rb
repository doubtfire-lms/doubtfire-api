class RoomLayout < ApplicationRecord
  belongs_to :room, inverse_of: :room_layouts
  belongs_to :created_by, class_name: 'User'
  has_many :room_tables, -> { order(:id) }, inverse_of: :room_layout, dependent: :destroy
  has_many :room_mask_points, -> { order(:position) }, inverse_of: :room_layout, dependent: :destroy
  has_many :tutorial_sessions, dependent: :nullify

  validates :source, inclusion: { in: %w[floor image] }, uniqueness: { scope: :room_id }
  validates :rotation, numericality: { only_integer: true, in: -360..360 }
  validates :scale, numericality: { in: 0.01..20 }
  validates :image_file_key, absence: true, if: -> { source == 'floor' }
  validates :image_file_key, presence: true, if: -> { source == 'image' }

  after_destroy_commit { RoomPlanImage.delete(image_file_key) }
end
