class RoomLayout < ApplicationRecord
  belongs_to :room
  belongs_to :created_by, class_name: 'User'
  has_many :room_tables, -> { order(:id) }, dependent: :destroy

  validates :room_id, uniqueness: true
  validate :geometry_is_a_document

  def next_table_label
    labels = room_tables.pluck(:label).to_set
    number = 1
    number += 1 while labels.include?(number.to_s)
    number.to_s
  end

  private

  def geometry_is_a_document
    errors.add(:geometry, 'must be a JSON object') unless geometry.is_a?(Hash)
  end
end
