#
# A meeting slot given to a group: one tutorial from the group set's meeting stream.
# Each slot goes to at most one group, and a group's slots are at different times.
#
class GroupMeetingSlot < ApplicationRecord
  belongs_to :group_set
  belongs_to :group
  belongs_to :tutorial

  validates :tutorial_id, uniqueness: { scope: :group_set_id, message: 'is already used by another group' }
  validate :group_must_be_in_group_set
  validate :tutorial_must_be_in_meeting_stream
  validate :tutorial_must_be_available_to_group
  validate :group_must_have_room_for_slot
  validate :group_must_not_meet_twice_at_the_same_time

  before_validation { self.group_set_id ||= group&.group_set_id }

  private

  def group_must_be_in_group_set
    return if group.nil? || group.group_set_id == group_set_id

    errors.add(:group, 'must belong to this group set')
  end

  def tutorial_must_be_in_meeting_stream
    return if tutorial.nil? || group_set.nil?
    return if group_set.meeting_tutorial_stream_id.present? && tutorial.tutorial_stream_id == group_set.meeting_tutorial_stream_id

    errors.add(:tutorial, "must be in the group set's meeting stream")
  end

  def tutorial_must_be_available_to_group
    return if group.nil? || tutorial_id.nil?
    return unless group.group_unavailable_slots.exists?(tutorial_id: tutorial_id)

    errors.add(:tutorial, 'is marked unavailable for this group')
  end

  def group_must_have_room_for_slot
    return if group.nil?

    others = group.group_meeting_slots.where.not(id: id).count
    errors.add(:group, "can have at most #{group.max_meeting_slots} meeting slots") if others >= group.max_meeting_slots
  end

  def group_must_not_meet_twice_at_the_same_time
    return if group.nil? || tutorial.nil?

    clash = group.group_meeting_slots.where.not(id: id).joins(:tutorial).exists?(
      tutorials: { meeting_day: tutorial.meeting_day, meeting_time: tutorial.meeting_time, campus_id: tutorial.campus_id }
    )
    errors.add(:tutorial, 'is at the same time as another of this group\'s slots') if clash
  end
end
