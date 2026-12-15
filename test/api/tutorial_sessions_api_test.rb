require 'test_helper'

class TutorialSessionsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  setup do
    @tutorial = FactoryBot.create(:tutorial, campus: nil, meeting_day: 'Monday', meeting_time: '10:00', duration_minutes: 120)
    @convenor = @tutorial.unit.convenors.first.user
    @tutor = FactoryBot.create(:user, :tutor)
    @tutorial.unit.employ_staff(@tutor, Role.tutor)
    @current = "/api/tutorials/#{@tutorial.id}/sessions/current"
    @start = Time.zone.local(2026, 12, 7, 10)
    travel_to @start
    add_auth_header_for(user: @tutor)
  end

  def test_lookup_does_not_create_a_session_and_join_is_shared
    get @current
    assert_equal 204, last_response.status
    assert_empty @tutorial.tutorial_sessions

    post "#{@current}/join"
    assert_equal 200, last_response.status, last_response.body
    id = last_response_body.fetch('id')
    assert_empty last_response_body.fetch('tables')
    post "#{@current}/join"
    assert_equal 200, last_response.status
    assert_equal 1, TutorialSession.find(id).tutorial_session_participants.sole.tutorial_session_participant_visits.count

    add_auth_header_for(user: @convenor)
    post "#{@current}/join"
    assert_equal id, last_response_body.fetch('id')
    get @current
    assert_equal [@tutor.id, @convenor.id], last_response_body.fetch('participants').pluck('user_id')

    post "/api/tutorial_sessions/#{id}/leave"
    assert_equal 204, last_response.status
    get "/api/tutorial_sessions/#{id}"
    assert_equal [@tutor.id], last_response_body.fetch('participants').pluck('user_id')
  end

  def test_only_present_tutors_can_change_their_own_queue
    session = TutorialSession.start!(tutorial: @tutorial, user: @convenor)
    path = "/api/tutorial_sessions/#{session.id}"
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 409, last_response.status

    post "#{@current}/join"
    patch "#{path}/participation", { personal_queue_open: true, user_id: @convenor.id }
    assert_equal 200, last_response.status, last_response.body
    assert_equal @tutor.id, last_response_body.fetch('user_id')
    assert last_response_body.fetch('personal_queue_open')
    assert_not session.tutorial_session_participants.find_by!(user: @convenor).personal_queue_open?

    student = session.tutorial_session_participants.create!(user: FactoryBot.create(:user, :student), role: :student)
    entry = student.tutorial_queue_entries.create!(tutorial_session: session, tutor: @tutor, queued_by: student.user)
    patch "#{path}/participation", { personal_queue_open: false }
    assert_equal 200, last_response.status, last_response.body
    assert_not last_response_body.fetch('personal_queue_open')
    assert_nil entry.reload.tutor_id
    assert entry.waiting?

    post "#{path}/leave"
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 409, last_response.status
  end

  def test_schedule_limits_writes_and_live_presence
    travel_to @start - 16.minutes
    post "#{@current}/join"
    assert_equal 409, last_response.status
    travel_to @start - 15.minutes
    post "#{@current}/join"
    assert_equal 200, last_response.status, last_response.body
    assert last_response_body.fetch('tutor_accessible')
    assert_not last_response_body.fetch('queue_open')
    path = "/api/tutorial_sessions/#{last_response_body.fetch('id')}"

    travel_to @start + 2.hours
    add_auth_header_for(user: @tutor)
    get path
    assert_equal 200, last_response.status, last_response.body
    assert_empty last_response_body.fetch('participants')
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 409, last_response.status
    post "#{path}/leave"
    assert_equal 409, last_response.status
  end

  def test_another_units_tutor_cannot_access_any_session_route
    session = TutorialSession.start!(tutorial: @tutorial, user: @convenor)
    path = "/api/tutorial_sessions/#{session.id}"
    add_auth_header_for(user: FactoryBot.create(:user, :tutor))
    get @current
    assert_equal 403, last_response.status
    post "#{@current}/join"
    assert_equal 403, last_response.status
    get path
    assert_equal 403, last_response.status
    patch "#{path}/participation", { personal_queue_open: true }
    assert_equal 403, last_response.status
    post "#{path}/leave"
    assert_equal 403, last_response.status
  end
end
