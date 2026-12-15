require 'test_helper'

class TutorialSessionParticipantTest < ActiveSupport::TestCase
  setup do
    tutorial = FactoryBot.create(:tutorial, campus: nil, meeting_day: 'Monday', meeting_time: '10:00', duration_minutes: 120)
    @start = Time.zone.local(2026, 12, 7, 10)
    travel_to @start
    @session = TutorialSession.start!(tutorial: tutorial, user: tutorial.unit.convenors.first.user)
    @participant = @session.tutorial_session_participants.sole
  end

  def test_attendance_excludes_gaps_and_stops_at_the_scheduled_end
    travel_to @start + 10.minutes
    @participant.leave!
    travel_to @start + 30.minutes
    assert_equal 10.minutes.to_i, @participant.total_attendance_duration

    @participant.join!
    travel_to @start + 45.minutes
    assert_equal 25.minutes.to_i, @participant.total_attendance_duration

    travel_to @start + 3.hours
    assert_equal 100.minutes.to_i, @participant.total_attendance_duration
    assert_not @participant.present_in_session?
  end
end
