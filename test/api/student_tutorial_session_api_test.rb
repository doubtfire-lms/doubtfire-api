require 'test_helper'

class StudentTutorialSessionApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  setup do
    @tutorial = FactoryBot.create(:tutorial, campus: nil, meeting_day: 'Monday', meeting_time: '10:00', duration_minutes: 120)
    @project = FactoryBot.create(:project, unit: @tutorial.unit)
    @project.tutorial_enrolments.create!(tutorial: @tutorial)
    @tutor = @tutorial.unit.convenors.first.user
    @path = "/api/projects/#{@project.id}/tutorials/#{@tutorial.id}/session"
    @start = Time.zone.local(2026, 12, 7, 10)
    travel_to @start
    add_auth_header_for(user: @project.user)
  end

  def test_waiting_does_not_open_the_room_or_record_a_visit
    get @path
    assert_equal 200, last_response.status
    assert_equal 'waiting', last_response_body.fetch('status')
    assert_nil last_response_body.fetch('session_id')
    assert_equal @start.iso8601, last_response_body.fetch('starts_at')
    assert_equal (@start + 2.hours).iso8601, last_response_body.fetch('ends_at')
    assert_not last_response_body.fetch('can_check_in')
    check_in('A1', 409)
    assert_empty @tutorial.tutorial_sessions

    session = TutorialSession.start!(tutorial: @tutorial, user: @tutor)
    get @path
    assert_equal 'waiting', last_response_body.fetch('status')
    check_in('A1', 409)
    assert_empty session.tutorial_session_participants.student
  end

  def test_allocated_student_can_only_confirm_their_own_table
    start_tutorial
    @table.update!(access: :assigned_only)
    @session.allocate_table!(project: @project, table: @table, allocated_by: @tutor)
    get @path
    assert_equal 200, last_response.status
    assert_equal 'ready', last_response_body.fetch('status')
    assert last_response_body.fetch('can_check_in')
    assert_equal({ 'id' => @table.id, 'label' => 'A1' }, last_response_body.fetch('allocated_table'))
    assert_nil last_response_body.fetch('current_table')
    assert_not last_response_body.fetch('checked_in')
    assert_empty @session.tutorial_session_participants.student

    check_in('B2', 400)
    assert_includes last_response_body.fetch('error'), 'allocated Table A1'
    assert_empty @session.tutorial_session_participants.student
    check_in(' a1 ', 200)
    assert_not last_response_body.fetch('can_check_in')
    assert_not last_response_body.fetch('can_change_table')
    assert_equal last_response_body.fetch('allocated_table'), last_response_body.fetch('current_table')

    other = @session.table_for_label!('B2')
    @session.allocate_table!(project: @project, table: other, allocated_by: @tutor)
    get @path
    assert last_response_body.fetch('can_change_table')
    assert_equal @table.id, last_response_body.dig('current_table', 'id')
    visit_id = last_response_body.fetch('current_visit_id')
    post "#{@path}/check_in", { table_label: 'B2', expected_table_id: other.id, expected_visit_id: visit_id }
    assert_equal 200, last_response.status
    assert_equal other.id, last_response_body.dig('current_table', 'id')
    assert_not last_response_body.fetch('can_change_table')
  end

  def test_check_in_requires_an_accessible_table
    start_tutorial
    get @path
    assert last_response_body.fetch('can_check_in')

    @table.update!(access: :assigned_only)
    other = @session.table_for_label!('B2')
    other.update!(access: :closed)
    get @path
    assert_not last_response_body.fetch('can_check_in')
    assert_equal 'There are no tables available. Please speak to your tutor.', last_response_body.fetch('check_in_error')

    @session.allocate_table!(project: @project, table: @table, allocated_by: @tutor)
    @table.update!(access: :closed)
    other.update!(access: :open)
    get @path
    assert_not last_response_body.fetch('can_check_in')
    assert_equal 'This table is currently closed.', last_response_body.fetch('check_in_error')
    assert_empty @session.tutorial_session_participants.student
  end

  def test_student_must_reconfirm_after_allocation_changes_or_removal
    start_tutorial
    @session.allocate_table!(project: @project, table: @table, allocated_by: @tutor)
    post "#{@path}/check_in", { table_label: 'A1', expected_table_id: nil }.to_json, 'CONTENT_TYPE' => 'application/json'
    assert_equal 409, last_response.status
    assert_equal @table.id, last_response_body.dig('session', 'allocated_table', 'id')

    other = @session.table_for_label!('B2')
    @session.allocate_table!(project: @project, table: other, allocated_by: @tutor)
    post "#{@path}/check_in", { table_label: 'A1', expected_table_id: @table.id }
    assert_equal 409, last_response.status
    assert_equal other.id, last_response_body.dig('session', 'allocated_table', 'id')

    @session.remove_from_table!(project: @project, table: other, removed_by: @tutor, allocated: true)
    post "#{@path}/check_in", { table_label: 'B2', expected_table_id: other.id }
    assert_equal 409, last_response.status
    assert_nil last_response_body.fetch('session').fetch('allocated_table')
    assert_empty @session.tutorial_session_participants.student
    check_in('B2', 200)
  end

  def test_open_table_check_in_is_idempotent_and_separate_from_attendance
    start_tutorial
    assert_no_difference('@project.engagements.count') do
      check_in('A1', 200)
      check_in('A1', 200)
      check_in('B2', 409)
    end
    get @path
    participant = @session.tutorial_session_participants.student.sole
    assert_equal(
      {
        'tutorial_id' => @tutorial.id, 'session_id' => @session.id, 'status' => 'checked_in',
        'current_visit_id' => participant.current_table_visit.id, 'checked_in_at' => @start.iso8601,
        'can_change_table' => true,
        'starts_at' => @start.iso8601, 'ends_at' => (@start + 2.hours).iso8601, 'can_check_in' => false,
        'allocated_table' => nil, 'current_table' => { 'id' => @table.id, 'label' => 'A1' }, 'checked_in' => true
      },
      last_response_body
    )
    assert_equal @table, participant.tutorial_session_table_visits.sole.tutorial_session_table
    assert_empty participant.tutorial_session_participant_visits
    assert_equal 0, participant.total_attendance_duration

    add_auth_header_for(user: @tutor)
    get "/api/tutorial_sessions/#{@session.id}"
    assert_includes last_response_body.fetch('participants').pluck('user_id'), @project.user_id
    get "/api/tutorial_sessions/#{@session.id}/allocations"
    assert_equal @table.id, last_response_body.sole.fetch('current_table_id')
  end

  def test_table_changes_require_the_current_visit_and_preserve_attendance
    start_tutorial
    check_in('A1', 200)
    participant = @session.tutorial_session_participants.student.sole
    first = participant.current_table_visit
    second = @session.table_for_label!('B2')
    move = { table_label: second.label, expected_visit_id: first.id }
    travel_to @start + 5.minutes
    second.update!(access: :closed)
    post "#{@path}/check_in", move
    assert_equal 400, last_response.status
    assert_nil first.reload.ended_at

    second.update!(access: :open)
    assert_no_difference('@project.engagements.count') do
      post "#{@path}/check_in", move
      assert_equal 200, last_response.status
      assert_equal second.id, last_response_body.dig('current_table', 'id')
      assert_equal Time.current.iso8601, last_response_body.fetch('checked_in_at')
      assert_equal Time.current, first.reload.ended_at
      post "#{@path}/check_in", move.merge(table_label: 'A1')
      assert_equal 409, last_response.status
      assert_equal second, participant.tutorial_session_table
    end
    assert_empty participant.tutorial_session_participant_visits
  end

  def test_qr_attendance_survives_table_change_removal_and_reentry
    start_tutorial
    check_in('A1', 200)
    visit_id = last_response_body.fetch('current_visit_id')
    scan = "/api/projects/#{@project.id}?record_attendance=true"
    add_auth_header_for(user: @tutor)
    get scan
    assert_equal 200, last_response.status
    attendance = @project.engagements.sole
    assert_equal 'Attendance', attendance.engagement_type

    travel_to @start + 20.minutes
    add_auth_header_for(user: @project.user)
    post "#{@path}/check_in", { table_label: 'B2', expected_visit_id: visit_id }
    assert_equal 200, last_response.status
    table_id = last_response_body.fetch('current_table').fetch('id')
    new_visit_id = last_response_body.fetch('current_visit_id')
    add_auth_header_for(user: @tutor)
    get scan
    assert_equal 200, last_response.status
    assert_equal attendance.attributes, @project.engagements.reload.sole.attributes

    delete "/api/tutorial_sessions/#{@session.id}/tables/#{table_id}/students/#{@project.id}",
           { allocated: false, visit_id: new_visit_id }
    assert_equal 204, last_response.status
    assert_equal attendance.attributes, @project.engagements.reload.sole.attributes

    travel_to @start + 40.minutes
    add_auth_header_for(user: @project.user)
    check_in('A1', 200)
    add_auth_header_for(user: @tutor)
    get scan
    assert_equal 200, last_response.status
    assert_equal attendance.attributes, @project.engagements.reload.sole.attributes
  end

  def test_unknown_restricted_and_closed_tables_do_not_leave_a_participant
    start_tutorial
    check_in('Unknown', 404)
    assert_equal "We couldn't find that table. Check the label and try again.", last_response_body.fetch('error')
    check_in(' ', 400)
    @table.update!(access: :assigned_only)
    check_in('A1', 400)
    assert_equal 'This table is reserved for allocated students.', last_response_body.fetch('error')
    @session.allocate_table!(project: @project, table: @table, allocated_by: @tutor)
    @table.update!(access: :closed)
    check_in('A1', 400)
    assert_equal 'This table is currently closed.', last_response_body.fetch('error')
    assert_empty @session.tutorial_session_participants.student
    assert_empty @table.tutorial_session_table_visits
  end

  def test_tutor_early_access_does_not_extend_student_check_in
    travel_to @start - 10.minutes
    add_auth_header_for(user: @project.user)
    start_tutorial
    get @path
    assert_equal 'waiting', last_response_body.fetch('status')
    check_in('A1', 409)
    travel_to @start
    check_in('A1', 200)
    travel_to @start + 2.hours
    add_auth_header_for(user: @project.user)
    get @path
    assert_equal 'ended', last_response_body.fetch('status')
    assert_not last_response_body.fetch('can_check_in')
    assert_not last_response_body.fetch('checked_in')
    assert_nil last_response_body.fetch('current_table')
    check_in('A1', 409)
    assert_equal 'ended', last_response_body.dig('session', 'status')
    assert_not @session.tutorial_session_participants.student.sole.present_in_session?
  end

  def test_project_ownership_and_enrolment_are_required_for_both_routes
    start_tutorial
    add_auth_header_for(user: @tutor)
    get @path
    assert_equal 403, last_response.status
    check_in('A1', 403)
    add_auth_header_for(user: @project.user)
    @project.tutorial_enrolments.destroy_all
    get @path
    assert_equal 403, last_response.status
    check_in('A1', 403)
    assert_empty @session.tutorial_session_participants.student
  end

  private

  def start_tutorial
    @session = TutorialSession.start!(tutorial: @tutorial, user: @tutor)
    @session.update!(started_at: Time.current)
    @table = @session.tutorial_session_tables.create!(label: 'A1', x: 0.2, y: 0.5)
    @session.tutorial_session_tables.create!(label: 'B2', x: 0.8, y: 0.5)
  end

  def check_in(label, expected_status)
    post "#{@path}/check_in", { table_label: label }
    assert_equal expected_status, last_response.status, last_response.body
  end
end
