class CourseUnitGroup < ApplicationRecord
  belongs_to :course
  has_many :course_unit_definitions, dependent: :nullify

  validates :name, presence: true
  validates :min_units, numericality: { only_integer: true, greater_than: 0 }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  # The API and CSV importer lock the course while changing group positions.
  validates :position, uniqueness: { scope: :course_id } # rubocop:disable Rails/UniqueValidationWithoutIndex
end
