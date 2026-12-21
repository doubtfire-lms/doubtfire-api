class TutorialSessionTableAllocation < ApplicationRecord
  belongs_to :tutorial_session
  belongs_to :tutorial_session_table
  belongs_to :project
  belongs_to :allocated_by, class_name: 'User'

  validates :project_id, uniqueness: { scope: :tutorial_session_id }
  validate :table_is_available
  validate :project_is_enrolled
  validate :allocated_by_unit_staff

  private

  def table_is_available
    return unless tutorial_session && tutorial_session_table

    if tutorial_session_table.tutorial_session_id != tutorial_session_id
      errors.add(:tutorial_session_table, 'must belong to the same tutorial session')
    elsif tutorial_session_table.lock!.access_closed?
      errors.add(:tutorial_session_table, 'is closed')
    end
  end

  def project_is_enrolled
    return unless tutorial_session && project
    return if tutorial_session.enrolled_projects.exists?(id: project_id)

    errors.add(:project, 'must be enrolled in the tutorial')
  end

  def allocated_by_unit_staff
    return unless tutorial_session && allocated_by
    return if tutorial_session.tutorial.unit.staff.exists?(user: allocated_by)

    errors.add(:allocated_by, 'must be a tutor or convenor in the unit')
  end
end
