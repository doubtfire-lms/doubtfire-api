require 'test_helper'

class AllocateDueGroupSetsJobTest < ActiveSupport::TestCase
  def test_allocates_only_preferential_sets_past_their_deadline
    unit = FactoryBot.create(:unit, with_students: false)
    due = create_set(unit, :preferential, Time.zone.now - 1.hour)
    future = create_set(unit, :preferential, Time.zone.now + 1.hour)
    no_deadline = create_set(unit, :preferential, nil)
    direct = create_set(unit, :direct, Time.zone.now - 1.hour)

    AllocateDueGroupSetsJob.new.perform

    assert due.reload.allocated?
    assert_not future.reload.allocated?
    assert_not no_deadline.reload.allocated?
    assert_not direct.reload.allocated?
  end

  def test_running_twice_allocates_once
    unit = FactoryBot.create(:unit, with_students: false)
    due = create_set(unit, :preferential, Time.zone.now - 1.hour)

    AllocateDueGroupSetsJob.new.perform
    first_run = due.reload.allocated_at
    AllocateDueGroupSetsJob.new.perform

    assert_equal first_run, due.reload.allocated_at
  end

  def test_one_failing_set_does_not_stop_the_others
    unit = FactoryBot.create(:unit, with_students: false)
    due = Array.new(2) { create_set(unit, :preferential, Time.zone.now - 1.hour) }

    tried = []
    failing_runner = lambda do |group_set|
      tried << group_set.id
      raise 'Something went wrong'
    end

    GroupAllocationRunner.stub(:new, failing_runner) { AllocateDueGroupSetsJob.new.perform }

    assert_empty due.map(&:id) - tried
  end

  def test_skips_inactive_units
    unit = FactoryBot.create(:unit, with_students: false, active: false)
    due = create_set(unit, :preferential, Time.zone.now - 1.hour)

    AllocateDueGroupSetsJob.new.perform

    assert_not due.reload.allocated?
  end

  def test_places_late_enrolments_after_allocation
    unit = FactoryBot.create(:unit, with_students: false)
    group_set = create_set(unit, :preferential, Time.zone.now - 10.days)
    FactoryBot.create(:group, group_set: group_set)
    group_set.update!(allocated_at: Time.zone.now - 9.days, late_preference_days: 7)
    late = unit.enrol_student(FactoryBot.create(:user, :student), unit.tutorials.first.campus)
    late.update_column(:created_at, Time.zone.now - 8.days)

    AllocateDueGroupSetsJob.new.perform

    assert_not_nil late.reload.group_for_groupset(group_set)
  end

  private

  def create_set(unit, allocation_type, due_at)
    FactoryBot.create(:group_set, unit: unit, allocation_type: allocation_type, preferences_due_at: due_at)
  end
end
