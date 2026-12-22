require 'test_helper'

class GroupPreferenceListTest < ActiveSupport::TestCase
  def setup
    @unit = FactoryBot.create(:unit, with_students: false, tutorials: 2)
    @tutorial, @other_tutorial = @unit.tutorials.order(:id).to_a
    @group_set = FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential, max_preferences: 3, max_avoids: 1)
    @groups = [@tutorial, @tutorial, @other_tutorial, @other_tutorial].map do |tutorial|
      FactoryBot.create(:group, group_set: @group_set, tutorial: tutorial)
    end
    @project = @unit.enrol_student(FactoryBot.create(:user, :student), @tutorial.campus)
    @project.enrol_in(@tutorial)
    @list = GroupPreferenceList.new(@group_set, @project)
  end

  def test_saves_preferred_in_order_and_avoid_without_a_rank
    assert @list.replace(preferred: [ids[2], ids[0]], avoid: [ids[1]]), @list.errors.join('. ')

    assert_equal [ids[2], ids[0]], @list.preferred_ids
    assert_equal [ids[1]], @list.avoid_ids
    assert_equal [1, 2], @group_set.group_preferences.preferred.where(project: @project).order(:rank).pluck(:rank)
  end

  def test_saving_again_replaces_the_old_list
    @list.replace(preferred: [ids[0], ids[1]], avoid: [ids[2]])
    assert @list.replace(preferred: [ids[3]], avoid: [])

    assert_equal [ids[3]], @list.preferred_ids
    assert_empty @list.avoid_ids
  end

  def test_empty_lists_clear_everything
    @list.replace(preferred: [ids[0]], avoid: [ids[1]])
    assert @list.replace(preferred: [], avoid: [])

    assert_equal 0, @group_set.group_preferences.where(project: @project).count
  end

  def test_rejects_lists_over_the_limits
    assert_not @list.replace(preferred: ids, avoid: [])
    assert_not @list.replace(preferred: [], avoid: [ids[0], ids[1]])
  end

  def test_no_limit_when_max_preferences_is_empty
    @group_set.update!(max_preferences: nil)

    assert @list.replace(preferred: ids, avoid: [])
  end

  def test_rejects_duplicates_and_groups_in_both_lists
    assert_not @list.replace(preferred: [ids[0], ids[0]], avoid: [])
    assert_not @list.replace(preferred: [ids[0]], avoid: [ids[0]])
  end

  def test_rejects_groups_from_another_group_set
    elsewhere = FactoryBot.create(:group, group_set: FactoryBot.create(:group_set, unit: @unit), tutorial: @tutorial)

    assert_not @list.replace(preferred: [elsewhere.id], avoid: [])
  end

  def test_rejects_other_tutorials_when_groups_stay_in_one_class
    @group_set.update!(keep_groups_in_same_class: true)

    assert @list.replace(preferred: [ids[0]], avoid: [])
    assert_not @list.replace(preferred: [ids[2]], avoid: [])
  end

  def test_rejects_changes_after_the_deadline
    @group_set.update!(preferences_due_at: Time.zone.now - 1.minute)

    assert_not @list.replace(preferred: [ids[0]], avoid: [])
  end

  def test_rejects_changes_before_preferences_open
    @group_set.update!(preferences_open_at: Time.zone.now + 1.day)

    assert_not @list.replace(preferred: [ids[0]], avoid: [])
  end

  def test_late_enrolments_can_set_preferences_after_allocation
    @group_set.update!(allocated_at: Time.zone.now - 1.day, late_preference_days: 7)
    assert @list.replace(preferred: [ids[0]], avoid: []), @list.errors.join('. ')

    # Once they are in a group, their window is over
    @groups.first.add_member(@project)
    assert_not @list.replace(preferred: [ids[1]], avoid: [])
  end

  def test_rejects_changes_once_the_late_window_closes
    @group_set.update!(allocated_at: Time.zone.now - 8.days, late_preference_days: 7)
    @project.update_column(:created_at, Time.zone.now - 10.days)

    assert_not @list.replace(preferred: [ids[0]], avoid: [])
  end

  def test_students_can_choose_other_tutorials_when_the_set_allows_it
    @group_set.update!(keep_groups_in_same_class: true, allow_preferences_outside_tutorial: true)

    assert @list.replace(preferred: [ids[2]], avoid: []), @list.errors.join('. ')
  end

  def test_saving_preferences_completes_the_group_preference_task
    task_definition = FactoryBot.create(:task_definition, unit: @unit, preference_group_set: @group_set)

    assert @list.replace(preferred: [ids[0]], avoid: [])
    assert_equal TaskStatus.complete, @project.task_for_task_definition(task_definition).reload.task_status
  end

  def test_only_avoiding_groups_does_not_complete_the_task
    task_definition = FactoryBot.create(:task_definition, unit: @unit, preference_group_set: @group_set)

    assert @list.replace(preferred: [], avoid: [ids[0]])
    assert_not_equal TaskStatus.complete, @project.task_for_task_definition(task_definition).task_status
  end

  def test_rejects_direct_group_sets
    @group_set.update!(allocation_type: :direct)

    assert_not @list.replace(preferred: [ids[0]], avoid: [])
  end

  def test_rejects_withdrawn_students
    @project.update!(enrolled: false)

    assert_not @list.replace(preferred: [ids[0]], avoid: [])
  end

  def test_a_rejected_save_keeps_the_old_list
    @list.replace(preferred: [ids[0]], avoid: [])

    assert_not @list.replace(preferred: ids, avoid: [])
    assert_not_empty @list.errors
    assert_equal [ids[0]], @list.preferred_ids
  end

  def test_saves_meeting_times_in_order
    add_meeting_times

    assert @list.replace(preferred: [ids[0]], avoid: [], preferred_times: [%w[Tuesday 10:00], %w[Monday 10:00]], avoid_times: []), @list.errors.join('. ')
    assert_equal [%w[Tuesday 10:00], %w[Monday 10:00]], @list.preferred_times
  end

  def test_leaving_times_out_keeps_the_saved_times
    add_meeting_times
    @list.replace(preferred: [], avoid: [], preferred_times: [%w[Monday 10:00]], avoid_times: [])

    assert @list.replace(preferred: [ids[1]], avoid: [])
    assert_equal [%w[Monday 10:00]], @list.preferred_times
  end

  def test_rejects_times_not_offered_at_the_students_campus
    add_meeting_times

    assert_not @list.replace(preferred: [], avoid: [], preferred_times: [%w[Sunday 03:00]], avoid_times: [])
  end

  def test_rejects_times_when_the_set_has_no_meeting_slots
    assert_not @list.replace(preferred: [], avoid: [], preferred_times: [%w[Monday 10:00]], avoid_times: [])
  end

  def test_empty_time_lists_are_fine_without_meeting_slots
    assert @list.replace(preferred: [ids[0]], avoid: [], preferred_times: [], avoid_times: []), @list.errors.join('. ')
  end

  def test_rejects_a_time_listed_twice
    add_meeting_times

    assert_not @list.replace(preferred: [], avoid: [], preferred_times: [%w[Monday 10:00]], avoid_times: [%w[Monday 10:00]])
  end

  private

  def ids
    @groups.map(&:id)
  end

  def add_meeting_times
    stream = FactoryBot.create(:tutorial_stream, unit: @unit)
    %w[Monday Tuesday].each do |day|
      FactoryBot.create(:tutorial, unit: @unit, tutorial_stream: stream, campus: @tutorial.campus, meeting_day: day, meeting_time: '10:00')
    end
    @group_set.update!(meeting_tutorial_stream: stream)
  end
end
