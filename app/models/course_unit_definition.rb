class CourseUnitDefinition < ApplicationRecord
  belongs_to :course
  belongs_to :unit_definition
  # Units without a group are core to the course.
  belongs_to :course_unit_group, optional: true

  validates :unit_definition_id, uniqueness: { scope: :course_id }
  validate :group_belongs_to_course

  private

  def group_belongs_to_course
    errors.add(:course_unit_group, 'must belong to the same course') if course_unit_group && course_unit_group.course_id != course_id
  end
end
