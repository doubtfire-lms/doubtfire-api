#
# A meeting slot a group cannot be given, for example because the company is not
# available at that time or does not operate at that campus.
#
class GroupUnavailableSlot < ApplicationRecord
  belongs_to :group
  belongs_to :tutorial

  validates :tutorial_id, uniqueness: { scope: :group_id }
  validate :tutorial_must_be_in_meeting_stream
  validate :slot_must_not_be_given_to_group

  private

  def tutorial_must_be_in_meeting_stream
    return if group.nil? || tutorial.nil?

    stream_id = group.group_set.meeting_tutorial_stream_id
    return if stream_id.present? && tutorial.tutorial_stream_id == stream_id

    errors.add(:tutorial, "must be in the group set's meeting stream")
  end

  def slot_must_not_be_given_to_group
    return if group.nil? || tutorial_id.nil?
    return unless group.group_meeting_slots.exists?(tutorial_id: tutorial_id)

    errors.add(:tutorial, 'is one of this group\'s meeting slots')
  end
end
