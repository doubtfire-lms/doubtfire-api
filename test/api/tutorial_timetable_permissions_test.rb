require 'test_helper'

class TutorialTimetablePermissionsTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  setup do
    @teaching_period = FactoryBot.create(:teaching_period, period: 'Timetable tests', start_date: Date.current - 1.week)
    @unit = create_unit
    @tutor = FactoryBot.create(:user, :tutor)
    @tutor_role = @unit.employ_staff(@tutor, Role.tutor)
    @tutorial = FactoryBot.create(:tutorial, unit: @unit, unit_role: @tutor_role, campus: nil)
  end

  def test_student_can_read_their_project_timetable_with_campus_and_unit_scope
    project = FactoryBot.create(:project, unit: @unit)
    campus_tutorial = FactoryBot.create(:tutorial, unit: @unit, campus: project.campus)
    other_campus = FactoryBot.create(:campus, abbreviation: 'OTHER')
    project.tutorial_enrolments.create!(tutorial: campus_tutorial)
    FactoryBot.create(:tutorial, unit: @unit, campus: other_campus)
    FactoryBot.create(:tutorial, unit: create_unit, campus: project.campus)
    add_auth_header_for(user: project.user)

    get project_timetable_path(project)

    assert_equal 200, last_response.status, last_response.body
    enrolments = last_response_body.to_h { |entry| [entry.fetch('id'), entry.fetch('isEnrolled')] }
    assert_equal({ @tutorial.id => false, campus_tutorial.id => true }, enrolments)

    add_auth_header_for(user: @tutor)
    get project_timetable_path(project)
    assert_equal 200, last_response.status, last_response.body
    assert_equal [campus_tutorial.id], last_response_body.select { |entry| entry.fetch('isEnrolled') }.pluck('id')
  end

  def test_student_cannot_read_another_students_project_timetable_in_the_same_unit
    project = FactoryBot.create(:project, unit: @unit)
    other_project = FactoryBot.create(:project, unit: @unit, campus: project.campus)
    add_auth_header_for(user: project.user)

    get project_timetable_path(other_project)

    assert_equal 403, last_response.status, last_response.body
  end

  def test_student_cannot_read_the_staff_or_institution_timetable
    project = FactoryBot.create(:project, unit: @unit)
    add_auth_header_for(user: project.user)

    get timetable_path(@unit)
    assert_equal 403, last_response.status, last_response.body

    get '/api/admin/timetable'
    assert_equal 403, last_response.status, last_response.body
  end

  def test_tutor_can_read_all_tutorials_in_their_unit_with_their_allocation_marked
    other_tutorial = FactoryBot.create(:tutorial, unit: @unit, unit_role: @unit.main_convenor, campus: nil)
    add_auth_header_for(user: @tutor)

    get timetable_path(@unit)

    assert_equal 200, last_response.status, last_response.body
    assert_not last_response_body.any? { |entry| entry.key?('isEnrolled') }
    allocations = last_response_body.to_h { |entry| [entry.fetch('id'), entry.fetch('isAssignedToMe')] }
    assert_equal({ @tutorial.id => true, other_tutorial.id => false }, allocations)

    entry = last_response_body.find { |tutorial| tutorial.fetch('id') == @tutorial.id }
    assert_equal Time.iso8601(entry.fetch('startAt')) - 15.minutes,
                 Time.iso8601(entry.fetch('tutorAccessibleFrom'))
  end

  def test_tutor_cannot_read_another_units_timetable_or_the_institution_timetable
    another_unit = create_unit
    add_auth_header_for(user: @tutor)

    get timetable_path(another_unit)
    assert_equal 403, last_response.status, last_response.body

    get '/api/admin/timetable'
    assert_equal 403, last_response.status, last_response.body
  end

  def test_allocated_tutor_cannot_create_update_or_delete_tutorials
    add_auth_header_for(user: @tutor)
    attributes = new_tutorial_attributes

    assert_no_difference -> { @unit.tutorials.count } do
      post_json '/api/tutorials', { tutorial: attributes }
      assert_equal 403, last_response.status, last_response.body
    end

    assert_no_changes -> { @tutorial.reload.meeting_time } do
      put_json "/api/tutorials/#{@tutorial.id}", { tutorial: { meeting_time: '11:00' } }
      assert_equal 403, last_response.status, last_response.body
    end

    assert_no_difference -> { @unit.tutorials.count } do
      delete "/api/tutorials/#{@tutorial.id}"
      assert_equal 403, last_response.status, last_response.body
    end
  end

  def test_convenor_can_read_their_unit_timetable_and_manage_its_tutorials
    add_auth_header_for(user: @unit.main_convenor_user)

    get timetable_path(@unit)
    assert_equal 200, last_response.status, last_response.body
    assert_equal [@tutorial.id], last_response_body.pluck('id')

    assert_can_manage_tutorials
  end

  def test_convenor_cannot_access_another_units_timetable_or_the_institution_timetable
    another_unit = create_unit
    other_tutorial = FactoryBot.create(:tutorial, unit: another_unit, campus: nil)
    add_auth_header_for(user: @unit.main_convenor_user)

    get timetable_path(another_unit)
    assert_equal 403, last_response.status, last_response.body

    get '/api/admin/timetable'
    assert_equal 403, last_response.status, last_response.body

    put_json "/api/tutorials/#{other_tutorial.id}", { tutorial: { meeting_time: '11:00' } }
    assert_equal 403, last_response.status, last_response.body
  end

  def test_admin_can_read_the_institution_timetable_and_manage_tutorials_without_a_unit_role
    another_unit = create_unit
    other_tutorial = FactoryBot.create(:tutorial, unit: another_unit, campus: nil)
    add_auth_header_for(user: FactoryBot.create(:user, :admin))

    get '/api/admin/timetable'
    assert_equal 200, last_response.status, last_response.body
    tutorial_ids = last_response_body.pluck('id')
    assert_includes tutorial_ids, @tutorial.id
    assert_includes tutorial_ids, other_tutorial.id

    assert_can_manage_tutorials
  end

  private

  def create_unit
    FactoryBot.create(:unit, teaching_period: @teaching_period, with_students: false, task_count: 0,
                             tutorials: 0, staff_count: 0, campus_count: 0, outcome_count: 0)
  end

  def timetable_path(unit)
    "/api/units/#{unit.id}/tutorials/timetable"
  end

  def project_timetable_path(project)
    "/api/projects/#{project.id}/tutorials/timetable"
  end

  def new_tutorial_attributes
    stream = FactoryBot.create(:tutorial_stream, unit: @unit)
    {
      unit_id: @unit.id,
      tutor_id: @tutor.id,
      tutorial_stream_abbr: stream.abbreviation,
      abbreviation: 'T-NEW',
      meeting_day: 'Tuesday',
      meeting_time: '10:00',
      meeting_location: 'Online',
      capacity: 20
    }
  end

  def assert_can_manage_tutorials
    post_json '/api/tutorials', { tutorial: new_tutorial_attributes }
    assert_equal 201, last_response.status, last_response.body
    tutorial = @unit.tutorials.find(last_response_body.fetch('id'))

    put_json "/api/tutorials/#{tutorial.id}", { tutorial: { meeting_time: '11:00' } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal '11:00', tutorial.reload.meeting_time

    delete "/api/tutorials/#{tutorial.id}"
    assert_equal 200, last_response.status, last_response.body
    assert_not Tutorial.exists?(tutorial.id)
  end
end
