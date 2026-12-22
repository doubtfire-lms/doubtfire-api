require 'test_helper'

class GroupAllocationRunnerMeetingSlotsTest < ActiveSupport::TestCase
  def setup
    @unit = FactoryBot.create(:unit, with_students: false)
    @campus = @unit.tutorials.first.campus
    @stream = FactoryBot.create(:tutorial_stream, unit: @unit)
    @monday = slot('Monday')
    @tuesday = slot('Tuesday')
    @group_set = FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential, meeting_tutorial_stream: @stream)
    @first, @second = FactoryBot.create_list(:group, 2, group_set: @group_set, tutorial: @unit.tutorials.first)
    @projects = Array.new(4) { enrol_student }
  end

  def test_groups_get_slots_and_students_get_one_of_their_groups_slots
    runner.run!

    [@first, @second].each { |group| assert_equal 1, group.group_meeting_slots.count }
    @projects.each do |project|
      group = project.reload.group_for_groupset(@group_set)
      assert_includes group.meeting_slot_tutorials, meeting_slot_of(project)
    end
  end

  def test_students_get_the_times_they_prefer
    @projects.each_with_index do |project, index|
      group, day = index.even? ? [@first, 'Monday'] : [@second, 'Tuesday']
      assert prefer(project, group, day)
    end

    runner.run!

    assert_equal [@monday.id], @first.group_meeting_slots.pluck(:tutorial_id)
    assert_equal [@tuesday.id], @second.group_meeting_slots.pluck(:tutorial_id)
    assert_equal @monday, meeting_slot_of(@projects[0])
    assert_equal @tuesday, meeting_slot_of(@projects[1])
  end

  def test_preview_saves_no_slots
    summary = runner.preview

    assert_equal 2, summary[:meeting_slots].values.flatten.size
    assert_equal 0, GroupMeetingSlot.count
    assert_equal 0, TutorialEnrolment.where(tutorial: [@monday, @tuesday]).count
  end

  def test_groups_keep_slots_staff_gave_them
    @first.group_meeting_slots.create!(tutorial: @tuesday)

    runner.run!

    assert_equal [@tuesday.id], @first.group_meeting_slots.pluck(:tutorial_id)
    assert_equal [@monday.id], @second.group_meeting_slots.pluck(:tutorial_id)
  end

  def test_late_students_join_a_slot_their_group_already_has
    runner.run!
    [@monday, @tuesday].each { |tutorial| tutorial.update!(capacity: 3) }
    late = enrol_student

    runner.place_late_students!(Time.zone.now + 8.days)

    group = late.reload.group_for_groupset(@group_set)
    assert_includes group.meeting_slot_tutorials, meeting_slot_of(late)
    assert_equal 2, GroupMeetingSlot.count
  end

  private

  def runner
    GroupAllocationRunner.new(@group_set)
  end

  def slot(day)
    FactoryBot.create(:tutorial, unit: @unit, tutorial_stream: @stream, campus: @campus, meeting_day: day, meeting_time: '10:00', capacity: 2)
  end

  def enrol_student
    @unit.enrol_student(FactoryBot.create(:user, :student), @campus)
  end

  def prefer(project, group, day)
    GroupPreferenceList.new(@group_set, project).replace(preferred: [group.id], avoid: [], preferred_times: [[day, '10:00']], avoid_times: [])
  end

  def meeting_slot_of(project)
    project.tutorial_enrolments.reload.map(&:tutorial).find { |tutorial| tutorial.tutorial_stream_id == @stream.id }
  end
end
