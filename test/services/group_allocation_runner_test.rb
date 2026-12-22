require 'test_helper'

class GroupAllocationRunnerTest < ActiveSupport::TestCase
  def setup
    @unit = FactoryBot.create(:unit, with_students: false)
    @tutorial = @unit.tutorials.first
    @group_set = FactoryBot.create(:group_set, unit: @unit, allocation_type: :preferential, capacity: 2)
    @groups = FactoryBot.create_list(:group, 2, group_set: @group_set, tutorial: @tutorial)
    @projects = Array.new(4) do
      project = @unit.enrol_student(FactoryBot.create(:user, :student), @tutorial.campus)
      project.enrol_in(@tutorial)
      project
    end
  end

  def test_preview_saves_nothing
    summary = runner.preview

    assert_equal 4, summary[:placed_count]
    assert_equal 0, GroupMembership.joins(:group).where(groups: { group_set_id: @group_set.id }).count
    assert_nil @group_set.reload.allocated_at
  end

  def test_run_saves_what_the_preview_showed
    preview = runner.preview
    runner.run!

    preview[:assignments].each do |row|
      assert_equal row[:group_id], Project.find(row[:project_id]).group_for_groupset(@group_set).id
    end
  end

  def test_run_records_the_time_and_leaves_the_set_unlocked
    runner.run!
    @group_set.reload

    assert @group_set.allocated?
    assert_not @group_set.locked
  end

  def test_a_group_set_is_only_allocated_once
    runner.run!

    assert_raises(GroupAllocationRunner::AlreadyAllocated) { runner.run! }
  end

  def test_direct_group_sets_are_refused
    @group_set.update!(allocation_type: :direct)

    assert_raises(GroupAllocationRunner::NotPreferential) { runner.preview }
  end

  def test_withdrawn_students_are_left_out
    @projects.first.update!(enrolled: false)

    placed_ids = runner.preview[:assignments].map { |row| row[:project_id] }
    assert_not_includes placed_ids, @projects.first.id
  end

  def test_students_already_in_a_group_stay_there
    @groups.first.add_member(@projects.first)
    runner.run!

    assert_equal @groups.first, @projects.first.reload.group_for_groupset(@group_set)
    assert_equal 2, @groups.first.student_count
  end

  def test_preferences_and_priority_rules_are_used
    first_group = @groups.first
    @projects.take(3).each do |project|
      assert GroupPreferenceList.new(@group_set, project).replace(preferred: [first_group.id], avoid: [])
    end
    GroupPriorityRule.create!(group: first_group, kind: :student, project: @projects[2], strength: :high)

    placed = runner.preview[:assignments].to_h { |row| [row[:project_id], row[:group_id]] }

    assert_equal first_group.id, placed[@projects[2].id]
    assert_equal 2, placed.values.count(first_group.id)
  end

  def test_late_enrolments_are_placed_after_their_window
    runner.run!
    @group_set.update!(capacity: 3)
    late = enrol_student

    runner.place_late_students!(Time.zone.now)
    assert_nil late.reload.group_for_groupset(@group_set)

    runner.place_late_students!(Time.zone.now + 8.days)
    assert_not_nil late.reload.group_for_groupset(@group_set)
  end

  def test_students_staff_remove_are_not_put_back
    runner.run!
    @group_set.update!(capacity: 3)
    removed = @projects.first
    removed.reload.group_for_groupset(@group_set).remove_member(removed)

    runner.place_late_students!(Time.zone.now + 30.days)

    assert_nil removed.reload.group_for_groupset(@group_set)
  end

  def test_students_can_be_moved_into_the_groups_tutorial
    other_tutorial = FactoryBot.create(:tutorial, unit: @unit, campus: @tutorial.campus)
    other_group = FactoryBot.create(:group, group_set: @group_set, tutorial: other_tutorial)
    @group_set.update!(keep_groups_in_same_class: true, allow_preferences_outside_tutorial: true)
    mover = @projects.first
    assert GroupPreferenceList.new(@group_set, mover).replace(preferred: [other_group.id], avoid: [])

    summary = runner.run!

    assert_equal other_group, mover.reload.group_for_groupset(@group_set)
    assert mover.enrolled_in?(other_tutorial)
    assert summary[:assignments].find { |row| row[:project_id] == mover.id }[:moves_tutorial]
  end

  private

  def enrol_student
    project = @unit.enrol_student(FactoryBot.create(:user, :student), @tutorial.campus)
    project.enrol_in(@tutorial)
    project
  end

  def runner
    GroupAllocationRunner.new(@group_set)
  end
end
