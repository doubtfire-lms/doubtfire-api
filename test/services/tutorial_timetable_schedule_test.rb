require 'test_helper'

class TutorialTimetableScheduleTest < ActiveSupport::TestCase
  def test_uses_campus_local_week_and_respects_access_boundaries
    tutorial = Tutorial.new(campus: Campus.new(timezone: 'Australia/Melbourne'),
                            meeting_day: 'Monday', meeting_time: '00:30', duration_minutes: 60)
    starts_at = Time.utc(2026, 12, 13, 13, 30)
    ends_at = starts_at + 1.hour

    assert_not TutorialTimetable::Schedule.new(tutorial, now: starts_at - 16.minutes).tutor_accessible?

    early = TutorialTimetable::Schedule.new(tutorial, now: starts_at - 15.minutes)
    assert_equal Date.new(2026, 12, 14), early.week_start_on
    assert_equal starts_at, early.starts_at
    assert_equal ends_at, early.ends_at
    assert early.tutor_accessible?
    assert_not early.queue_open?

    assert TutorialTimetable::Schedule.new(tutorial, now: starts_at).queue_open?
    finished = TutorialTimetable::Schedule.new(tutorial, now: ends_at)
    assert_not finished.queue_open?
    assert_not finished.tutor_accessible?
  end

  def test_explicit_week_and_application_timezone_for_tutorials_without_campus
    Time.use_zone('UTC') do
      tutorial = Tutorial.new(meeting_day: 'Wednesday', meeting_time: '10:00', duration_minutes: 90)
      schedule = TutorialTimetable::Schedule.new(tutorial, week_start: Date.new(2026, 12, 16))

      assert_equal Time.zone, schedule.timezone
      assert_equal Date.new(2026, 12, 14), schedule.week_start_on
      assert_equal Time.utc(2026, 12, 16, 10), schedule.starts_at
    end
  end

  def test_incomplete_schedule_does_not_allow_access
    schedule = TutorialTimetable::Schedule.new(Tutorial.new(meeting_day: 'Monday'))

    assert_nil schedule.starts_at
    assert_nil schedule.ends_at
    assert_nil schedule.tutor_accessible_from
    assert_not schedule.tutor_accessible?
    assert_not schedule.queue_open?
  end
end
