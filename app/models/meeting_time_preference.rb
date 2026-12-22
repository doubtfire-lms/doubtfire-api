#
# One entry in a student's ranking of meeting times for a group set with meeting slots.
# Times, not slots, are ranked, so every slot at that day and time shares the entry.
#
class MeetingTimePreference < ApplicationRecord
  belongs_to :group_set
  belongs_to :project

  enum :kind, { preferred: 0, avoid: 1 }

  validates :meeting_day, :meeting_time, presence: true
  validates :rank, presence: true, numericality: { only_integer: true, greater_than: 0 }, if: :preferred?
  validates :rank, absence: true, if: :avoid?
  validate :project_must_be_in_unit

  def time
    [meeting_day, meeting_time]
  end

  private

  def project_must_be_in_unit
    return if project.nil? || group_set.nil? || project.unit_id == group_set.unit_id

    errors.add(:project, "must be in the group set's unit")
  end
end
