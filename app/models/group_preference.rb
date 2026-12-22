#
# One entry in a student's preference list for a preferential group set.
# Preferred entries have a rank (1 is first choice). Avoid entries have no rank.
#
class GroupPreference < ApplicationRecord
  belongs_to :group_set
  belongs_to :project
  belongs_to :group

  enum :kind, { preferred: 0, avoid: 1 }

  validates :rank, presence: true, numericality: { only_integer: true, greater_than: 0 }, if: :preferred?
  validates :rank, absence: true, if: :avoid?
  validate :group_must_be_in_group_set
  validate :project_must_be_in_unit

  private

  def group_must_be_in_group_set
    return if group.nil? || group.group_set_id == group_set_id

    errors.add(:group, 'must belong to this group set')
  end

  def project_must_be_in_unit
    return if project.nil? || group_set.nil? || project.unit_id == group_set.unit_id

    errors.add(:project, "must be in the group set's unit")
  end
end
