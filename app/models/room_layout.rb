class RoomLayout < ApplicationRecord
  belongs_to :room
  belongs_to :created_by, class_name: 'User'
  has_many :room_tables, -> { order(:id) }, inverse_of: :room_layout, dependent: :destroy

  attribute :geometry, :json

  # Floor masks use the shared floor canvas. Standalone images use their own bounds.
  # Existing freehand drawings also live in geometry and require neither key.
  store_accessor :geometry, :mask_points, :image_file_key

  validates :room_id, uniqueness: true
  validate :validate_geometry

  def next_table_label
    labels = room_tables.pluck(:label).to_set
    number = 1
    number += 1 while labels.include?(number.to_s)
    number.to_s
  end

  def tables_revision
    values = room_tables.map { |table| [table.id, table.label, table.x, table.y] }
    Digest::SHA256.hexdigest([id, values].to_json)
  end

  private

  def validate_geometry
    unless geometry.is_a?(Hash)
      errors.add(:geometry, 'must be a JSON object')
      return
    end

    if image_file_key && !(image_file_key.is_a?(String) && image_file_key.present?)
      errors.add(:image_file_key, 'must be a non-empty file reference')
    end
    return if mask_points.nil?

    errors.add(:image_file_key, 'cannot be combined with a floor mask') if image_file_key
    return if mask_points.is_a?(Array) && mask_points.uniq.size >= 3 && mask_points.all? { |point| valid_point?(point) }

    errors.add(:mask_points, 'must contain at least three distinct floor coordinates')
  end

  def valid_point?(point)
    point.is_a?(Hash) && %w[x y].all? { |axis| point[axis].is_a?(Numeric) && point[axis].finite? }
  end
end
