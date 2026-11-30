class CourseUnitGroup < ApplicationRecord
  belongs_to :course
  has_many :course_unit_definitions, dependent: :nullify

  validates :name, presence: true
  validates :min_units, numericality: { only_integer: true, greater_than: 0 }
end
