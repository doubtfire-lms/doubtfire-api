# frozen_string_literal: true

require 'test_helper'

class RefreshTaWorkloadJobTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  def test_only_schedules_active_units_through_the_marking_window
    period = FactoryBot.create(:teaching_period, start_date: 14.weeks.ago, end_date: 1.week.ago, active_until: 1.week.from_now)
    marking = create_unit(teaching_period: period)
    current = create_unit
    disabled = create_unit(active: false)
    ended = create_unit(start_date: 20.weeks.ago, end_date: 1.week.ago)
    future = create_unit(start_date: 1.week.from_now, end_date: 12.weeks.from_now)
    queued = []
    RefreshTaWorkloadJob.stub(:perform_async, ->(id) { queued << id }) do
      RefreshTaWorkloadJob.new.perform
    end
    assert_includes queued, current.id
    assert_includes queued, marking.id
    [disabled, ended, future].each { |unit| assert_not_includes queued, unit.id }

    current.update!(active: false)
    TaWorkloadReport.stub(:new, ->(*) { flunk 'Unit was disabled after scheduling' }) do
      RefreshTaWorkloadJob.new.perform(current.id)
    end
  end

  def test_refresh_replaces_the_current_week_only_and_keeps_previous_results_on_failure
    unit = create_unit
    zone = Time.find_zone!('Australia/Melbourne')
    unit.main_convenor_user.update!(timezone: zone.name)
    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)
    monday = zone.today.beginning_of_week(:monday)
    current = TaWorkloadReport.new(unit, zone)
    previous = TaWorkloadReport.new(unit, zone, monday - 7)
    job = RefreshTaWorkloadJob.new

    DashboardReports.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      assert_equal [], current.rows
      start = monday.in_time_zone(zone)
      FactoryBot.create(:marking_session, unit: unit, user: tutor, start_time: start, end_time: start + 10.minutes)
      job.perform(unit.id)
      assert_nil DashboardReports.cache.read(previous.cache_key)
      expected = [{ user_id: tutor.id, minutes: 10, students_marked: 0 }]
      assert_equal expected, current.rows

      unit.stub(:marking_sessions, -> { raise 'Report failed' }) do
        assert_raises(RuntimeError) { current.refresh! }
      end
      travel(20.minutes) { assert_equal expected, DashboardReports.cache.read(current.cache_key) }
      travel(61.minutes) { assert_nil DashboardReports.cache.read(current.cache_key) }
    end
  end

  private

  def create_unit(**attrs)
    FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0, staff_count: 0, **attrs)
  end
end
