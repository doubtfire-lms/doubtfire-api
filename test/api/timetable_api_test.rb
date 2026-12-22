require 'test_helper'

class TimetableApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def setup
    @monday = Date.current.beginning_of_week + 1.week
    @period = FactoryBot.create(:teaching_period, period: 'Timetable', start_date: @monday - 2.weeks)
    @unit = FactoryBot.create(:unit, teaching_period: @period, with_students: false, tutorials: 0, task_count: 0)
    add_auth_header_for(user: FactoryBot.create(:user, :admin))
  end

  def test_break_applies_only_to_the_matching_campus_and_local_day
    campus = FactoryBot.create(:campus, timezone: 'Pacific/Auckland')
    other_campus = FactoryBot.create(:campus)
    @period.add_break(@monday, 1, [campus.id], 'Campus holiday', false)
    early = FactoryBot.create(:tutorial, unit: @unit, campus: campus, meeting_time: '00:30')
    elsewhere = FactoryBot.create(:tutorial, unit: @unit, campus: other_campus)
    resumed = FactoryBot.create(:tutorial, unit: @unit, campus: campus, meeting_day: 'Tuesday')

    labels = timetable_break_labels
    assert_equal 'Campus holiday', labels.fetch(early.id)
    assert_nil labels.fetch(elsewhere.id)
    assert_nil labels.fetch(resumed.id)
  end

  def test_unlabelled_break_applies_to_all_campuses
    @period.add_break(@monday, 7)
    tutorial = FactoryBot.create(:tutorial, unit: @unit)
    unassigned = FactoryBot.create(:tutorial, unit: @unit, campus: nil)
    unplaced = FactoryBot.create(:tutorial, unit: @unit, meeting_day: nil)

    labels = timetable_break_labels
    assert_equal 'Teaching period break', labels.fetch(tutorial.id)
    assert_equal 'Teaching period break', labels.fetch(unassigned.id)
    assert_nil labels.fetch(unplaced.id)
  end

  private

  def timetable_break_labels
    get '/api/admin/timetable', week_start: @monday.iso8601
    assert_equal 200, last_response.status
    last_response_body.to_h { |tutorial| [tutorial.fetch('id'), tutorial.fetch('breakLabel')] }
  end
end
