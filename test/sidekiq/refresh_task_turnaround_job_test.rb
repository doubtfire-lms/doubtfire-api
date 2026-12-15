# frozen_string_literal: true

require 'test_helper'

class RefreshTaskTurnaroundJobTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  def test_turnaround_refresh_includes_the_marking_window_but_skips_future_inactive_and_ended_units
    now = Time.current
    period = FactoryBot.create(:teaching_period, start_date: now - 14.weeks, end_date: now - 1.week, active_until: now + 1.week)
    expired = FactoryBot.create(:teaching_period, start_date: now - 20.weeks, end_date: now - 4.weeks, active_until: now - 1.week)
    marking = create_unit(teaching_period: period)
    past = create_unit(teaching_period: expired)
    current = create_unit
    future = create_unit(start_date: now + 1.week, end_date: now + 15.weeks)
    inactive = create_unit(active: false)
    ended = create_unit(start_date: now - 20.weeks, end_date: now - 1.week)

    queued = []
    RefreshTaskTurnaroundJob.stub(:perform_async, ->(id) { queued << id }) do
      RefreshTaskTurnaroundJob.new.perform
    end
    assert_includes queued, marking.id
    assert_includes queued, current.id
    [past, future, inactive, ended].each { |unit| assert_not_includes queued, unit.id }

    # Opening an old dashboard can still populate its cache on demand.
    RefreshTaskTurnaroundJob.new.perform(past.id)
    assert_equal [], RefreshTaskTurnaroundJob.cached_rows(past.id)
  end

  def test_replacing_a_report_only_updates_one_unit_and_keeps_the_previous_result_on_failure
    unit = create_unit
    other = create_unit
    job = RefreshTaskTurnaroundJob.new
    job.perform(unit.id)
    assert_nil RefreshTaskTurnaroundJob.cached_rows(other.id)

    TaskTurnaroundReport.stub(:new, ->(_unit) { raise 'Report failed' }) do
      assert_raises(RuntimeError) { job.perform(unit.id) }
    end

    assert_equal [], RefreshTaskTurnaroundJob.cached_rows(unit.id)
  end

  def test_a_report_outlives_a_delayed_refresh_but_expires_after_an_hour
    unit = create_unit
    RefreshTaskTurnaroundJob.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      RefreshTaskTurnaroundJob.new.perform(unit.id)
      travel 20.minutes do
        assert_equal [], RefreshTaskTurnaroundJob.cached_rows(unit.id)
      end
      travel 61.minutes do
        assert_nil RefreshTaskTurnaroundJob.cached_rows(unit.id)
      end
    end
  end

  private

  def create_unit(**attrs)
    FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0, staff_count: 0, **attrs)
  end
end
