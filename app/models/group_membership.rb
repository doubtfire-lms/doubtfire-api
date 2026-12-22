#
# Records which students are in this group... used to determine the related students on submission
#
class GroupMembership < ApplicationRecord

  belongs_to :group, optional: false
  belongs_to :project, optional: false
  has_one :group_set, through: :group

  validate :must_be_in_same_tutorial, if: :restricted_to_tutorial?
  before_save :reserve_program_place
  after_save :record_program_choice

  def reserve_program_place
    ProgramMembership.reserve!(self) if project.unit.program_id? && active && project.enrolled?
  end

  def record_program_choice
    return if ProgramSyncContext.assigning_groups || !project.unit.program_id?

    ProgramMembership.record!(self) if saved_change_to_group_id? || saved_change_to_active?
  end

  def restricted_to_tutorial?
    project.enrolled && active && group_set.keep_groups_in_same_class
  end

  def must_be_in_same_tutorial
    if project.enrolled && active && !in_group_tutorial?(group.tutorial)
      errors.add(:group, "requires all students to be in the #{group.tutorial.abbreviation} tutorial which is not the case for #{project.student.name}.")
    end
  end

  def in_group_tutorial?(tutorial)
    project.enrolled_in? tutorial
  end
end
