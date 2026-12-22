require 'test_helper'

class GroupMeetingSlotTest < ActiveSupport::TestCase
  def setup
    @unit = FactoryBot.create(:unit, with_students: false)
    @campus = @unit.tutorials.first.campus
    @stream = FactoryBot.create(:tutorial_stream, unit: @unit)
    @group_set = FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential, meeting_tutorial_stream: @stream)
    @group, @other = FactoryBot.create_list(:group, 2, group_set: @group_set, tutorial: @unit.tutorials.first)
    @monday = slot('Monday')
    @tuesday = slot('Tuesday')
  end

  def test_a_slot_goes_to_one_group
    @group.group_meeting_slots.create!(tutorial: @monday)

    assert_not build_slot(@other, @monday).valid?
  end

  def test_slots_come_from_the_meeting_stream
    assert_not build_slot(@group, @unit.tutorials.first).valid?
    assert_not GroupUnavailableSlot.new(group: @group, tutorial: @unit.tutorials.first).valid?
  end

  def test_a_group_cannot_get_a_slot_it_cannot_use
    @group.group_unavailable_slots.create!(tutorial: @monday)

    assert_not build_slot(@group, @monday).valid?
  end

  def test_a_group_cannot_mark_its_own_slot_unavailable
    @group.group_meeting_slots.create!(tutorial: @monday)

    assert_not GroupUnavailableSlot.new(group: @group, tutorial: @monday).valid?
  end

  def test_a_group_has_at_most_its_maximum_slots
    @group.group_meeting_slots.create!(tutorial: @monday)
    assert_not build_slot(@group, @tuesday).valid?

    @group.update!(max_meeting_slots: 2)
    assert build_slot(@group, @tuesday).valid?
  end

  def test_a_group_does_not_meet_twice_at_the_same_time
    @group.update!(max_meeting_slots: 2)
    @group.group_meeting_slots.create!(tutorial: @monday)

    assert_not @group.group_meeting_slots.new(tutorial: slot('Monday')).valid?
  end

  def test_the_meeting_stream_must_be_in_the_unit
    @group_set.meeting_tutorial_stream = FactoryBot.create(:tutorial_stream)

    assert_not @group_set.valid?
  end

  def test_the_meeting_stream_cannot_change_while_groups_have_slots
    @group.group_meeting_slots.create!(tutorial: @monday)
    @group_set.meeting_tutorial_stream = FactoryBot.create(:tutorial_stream, unit: @unit)

    assert_not @group_set.valid?
  end

  def test_students_see_each_meeting_time_at_their_campus_once
    project = @unit.enrol_student(FactoryBot.create(:user, :student), @campus)
    slot('Monday') # a second room at the same time
    FactoryBot.create(:tutorial, unit: @unit, tutorial_stream: @stream, campus: FactoryBot.create(:campus), meeting_day: 'Wednesday', meeting_time: '10:00')

    assert_equal [%w[Monday 10:00], %w[Tuesday 10:00]], @group_set.meeting_times_for(project)
  end

  private

  # Built outside the group's association, so saving the group does not save it too
  def build_slot(group, tutorial)
    GroupMeetingSlot.new(group: group, tutorial: tutorial)
  end

  def slot(day)
    FactoryBot.create(:tutorial, unit: @unit, tutorial_stream: @stream, campus: @campus, meeting_day: day, meeting_time: '10:00', capacity: 3)
  end
end
