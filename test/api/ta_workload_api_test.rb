# frozen_string_literal: true

require 'test_helper'

class TaWorkloadApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper
  include ActiveSupport::Testing::TimeHelpers

  def setup
    @unit = FactoryBot.create(:unit, with_students: false, task_count: 0)
    @tutor = FactoryBot.create(:user, :tutor)
    @unit.employ_staff(@tutor, Role.tutor)
    @path = "/api/units/#{@unit.id}/ta_workload"
    @monday = Time.find_zone!('Australia/Melbourne').local(2026, 9, 28)
    @params = { week_start: @monday.to_date.iso8601, timezone: 'Australia/Melbourne' }
    add_auth_header_for(user: @unit.main_convenor_user)
  end

  def test_counts_each_student_once_per_ta_and_sums_each_non_tutorial_session_once
    student = FactoryBot.create(:project, unit: @unit)
    other = FactoryBot.create(:project, unit: @unit)
    second_tutor = FactoryBot.create(:user, :tutor)
    @unit.employ_staff(second_tutor, Role.tutor)
    observer = FactoryBot.create(:user, :tutor)
    @unit.employ_staff(observer, Role.tutor).update!(observer_only: true)

    first = session_at(@monday, duration: 10.minutes + 45.seconds, during_tutorial: nil)
    first.session_activities.create!(action: 'assessing', project: student)
    first.session_activities.create!(action: 'assessing', project: other)
    second = session_at(@monday + 1.day, duration: 20.minutes + 30.seconds)
    second.session_activities.create!(action: 'assessing', project: student)
    session_at(@monday, user: second_tutor).session_activities.create!(action: 'assessing', project: student)
    session_at(@monday, during_tutorial: true).session_activities.create!(action: 'assessing', project: FactoryBot.create(:project, unit: @unit))
    session_at(@monday, user: observer)
    session_at(@monday, user: @unit.main_convenor_user)

    get @path, @params
    assert_equal 200, last_response.status
    totals = last_response_body.sort_by { |row| row['user_id'] }
    assert_equal [
      { 'user_id' => @tutor.id, 'minutes' => 30, 'students_marked' => 2 },
      { 'user_id' => second_tutor.id, 'minutes' => 5, 'students_marked' => 1 }
    ], totals
  end

  def test_week_boundaries_follow_local_midnight_across_daylight_saving
    session_at(@monday - 1.minute)
    session_at(@monday)
    session_at(@monday + 7.days - 1.minute)
    session_at(@monday + 7.days, duration: 30.minutes)

    get @path, @params
    assert_equal 10, last_response_body.first['minutes']
    get @path, @params.merge(timezone: 'UTC')
    assert_equal 35, last_response_body.first['minutes']
    get @path, @params.merge(week_start: (@monday + 7.days).to_date.iso8601)
    assert_equal 30, last_response_body.first['minutes']
  end

  def test_inactive_unit_is_cached_on_request_without_queuing_a_job
    @unit.update!(active: false)
    DashboardReports.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      RefreshTaWorkloadJob.stub(:perform_async, ->(*) { flunk 'Fetching historical weeks should not queue jobs' }) do
        get @path, @params
        assert_equal 200, last_response.status
        assert_equal [], last_response_body
        session_at(@monday).session_activities.create!(action: 'add-comment', project: FactoryBot.create(:project, unit: @unit))
        travel(20.minutes) do
          get @path, @params
          assert_equal [], last_response_body
        end
        travel(61.minutes) do
          get @path, @params
          assert_equal [{ 'user_id' => @tutor.id, 'minutes' => 5, 'students_marked' => 0 }], last_response_body
        end
      end
    end
  end

  def test_checks_overview_permission_before_serving_cached_totals
    session_at(@monday)
    admin = FactoryBot.create(:user, :admin)
    @unit.employ_staff(admin, Role.tutor)
    observer = FactoryBot.create(:user, :tutor, observe_all_units: true)
    [@unit.main_convenor_user, admin, observer].each do |viewer|
      add_auth_header_for(user: viewer)
      get @path, @params
      assert_equal 200, last_response.status
      assert_equal [@tutor.id], last_response_body.pluck('user_id')
    end

    @unit.employ_staff(observer, Role.tutor)
    [@tutor, observer, FactoryBot.create(:project, unit: @unit).user].each do |viewer|
      add_auth_header_for(user: viewer)
      get @path, @params
      assert_equal 403, last_response.status
    end
  end

  def test_rejects_non_mondays_and_invalid_timezones
    get @path, @params.merge(week_start: '2026-09-29')
    assert_equal 400, last_response.status
    get @path, @params.merge(timezone: 'Unknown/City')
    assert_equal 400, last_response.status
  end

  private

  def session_at(start, user: @tutor, duration: 5.minutes, during_tutorial: false)
    FactoryBot.create(:marking_session, unit: @unit, user: user, start_time: start, end_time: start + duration, during_tutorial: during_tutorial)
  end
end
