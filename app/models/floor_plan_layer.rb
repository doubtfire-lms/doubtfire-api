class FloorPlanLayer < ApplicationRecord
  belongs_to :building_floor

  attribute :alignment, :json

  validates :name, :file_key, presence: true
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 },
                       uniqueness: { scope: :building_floor_id }
  validate :alignment_is_a_document

  private

  def alignment_is_a_document
    errors.add(:alignment, 'must be a JSON object') unless alignment.nil? || alignment.is_a?(Hash)
  end
end
