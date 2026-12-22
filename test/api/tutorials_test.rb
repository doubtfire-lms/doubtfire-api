require 'test_helper'

class TutorialsTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def test_room_search_matches_the_dotted_location_within_the_selected_campus
    unit = FactoryBot.create(:unit)
    campus = FactoryBot.create(:campus)
    room = create_searchable_room(campus)
    room.building_floor.rooms.create!(room_code: 'LG02A', active: false)
    create_searchable_room(FactoryBot.create(:campus))
    path = "/api/units/#{unit.id}/campuses/#{campus.id}/rooms"

    add_auth_header_for(user: unit.main_convenor_user)
    get path, { query: 'building 94.lg.lg02' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal [room.id], last_response_body.pluck('id')
    assert_equal 'Building 94 · Alan Finkel Building · Floor LG · LG02', last_response_body.first.fetch('location_label')

    get path, { query: 'LG02A' }
    assert_equal 200, last_response.status, last_response.body
    assert_empty last_response_body

    add_auth_header_for(user: FactoryBot.create(:user, :student))
    get path, { query: 'LG02' }
    assert_equal 403, last_response.status
  end

  def test_editing_a_tutorial_can_link_a_room_and_return_to_free_text
    campus = FactoryBot.create(:campus)
    room = create_searchable_room(campus)
    tutorial = FactoryBot.create(:tutorial, campus: campus)
    path = "/api/tutorials/#{tutorial.id}"
    location = 'Building 94 · Alan Finkel Building · Floor LG · LG02'

    add_auth_header_for(user: tutorial.unit.main_convenor_user)
    put_json path, { tutorial: { room_id: room.id, meeting_location: location } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal [room.id, location], last_response_body.values_at('room_id', 'meeting_location')
    assert_equal room, tutorial.reload.room

    put_json path, { tutorial: { room_id: nil, meeting_location: 'Online' } }
    assert_equal 200, last_response.status, last_response.body
    assert_nil last_response_body.fetch('room_id')
    assert_nil last_response_body.fetch('room')
    assert_equal 'Online', tutorial.reload.meeting_location
    assert_nil tutorial.room_id
  end

  def test_room_search_uses_a_room_name_that_contains_its_code_as_a_suffix
    campus = FactoryBot.create(:campus)
    building = campus.buildings.create!(code: 'Building 6A', full_name: 'Building 06A')
    floor = building.building_floors.create!(code: '04', display_name: 'Level 04', level: 4)
    room = floor.rooms.create!(room_code: '6422', name: 'ALC 6422')
    unit = FactoryBot.create(:unit)

    add_auth_header_for(user: unit.main_convenor_user)
    get "/api/units/#{unit.id}/campuses/#{campus.id}/rooms", { query: '6422' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal [room.id, '6422', '04', 'Floor 4', 'Building 6A · Building 06A · Floor 4 · ALC 6422'],
                 last_response_body.first.values_at('id', 'room_code', 'floor_code', 'floor_label', 'location_label')
  end

  def test_fetching_a_unit_returns_current_room_details_for_linked_tutorials
    campus = FactoryBot.create(:campus)
    room = create_searchable_room(campus)
    tutorial = FactoryBot.create(:tutorial, campus: campus, room: room, meeting_location: 'Previous location label')
    room.update!(room_code: 'LG03', name: 'Teaching Room LG03')

    add_auth_header_for(user: tutorial.unit.main_convenor_user)
    get "/api/units/#{tutorial.unit_id}"
    assert_equal 200, last_response.status, last_response.body
    fetched = last_response_body.fetch('tutorials').find { |row| row.fetch('id') == tutorial.id }
    assert_equal 'Previous location label', fetched.fetch('meeting_location')
    assert_equal [room.id, 'Building 94', 'Alan Finkel Building', 'LG', 'LG03', 'Teaching Room LG03'],
                 fetched.fetch('room').values_at('id', 'building_code', 'building_name', 'floor_code', 'room_code', 'display_code')
    assert_equal 'Floor LG', fetched.fetch('room').fetch('floor_label')
  end

  # --------------------------------------------------------------------------- #
  # --- Endpoint testing for:
  # ------- /api/tutorials
  # ------- POST PUT DELETE

  # --------------------------------------------------------------------------- #

  # ####----------POST tests - Create tutorial----------#####

  def assert_tutorial_model_response(response, expected)
    assert_json_matches_model expected, response, %w[id meeting_day meeting_time meeting_location abbreviation campus_id capacity]
  end

  # Testing for successful POST creations
  def test_unit_main_convenor_can_post_tutorials
    unit = create_tutorial_unit
    attributes = tutorial_attributes(unit)
    add_auth_header_for(user: unit.main_convenor_user)

    assert_tutorial_created(attributes)
    assert_tutorial_model_response last_response_body, attributes.merge(id: Tutorial.last.id)
  end

  def test_unit_admin_can_post_tutorials
    unit = create_tutorial_unit
    attributes = tutorial_attributes(unit)
    add_auth_header_for(user: create_unit_admin(unit))

    assert_tutorial_created(attributes)
    assert_tutorial_model_response last_response_body, attributes.merge(id: Tutorial.last.id)
  end

  def test_post_tutorial_with_string_meeting_time
    unit = create_tutorial_unit
    attributes = tutorial_attributes(unit, tutor_id: unit.tutors.second.id, abbreviation: 'La011', meeting_time: 'string')
    add_auth_header_for(user: unit.main_convenor_user)

    assert_tutorial_created(attributes)
    assert_tutorial_model_response last_response_body, Tutorial.last
  end

  # Testing for POST failures
  def test_post_tutorial_with_incorrect_auth_token
    attributes = tutorial_attributes(create_tutorial_unit)
    add_auth_header_for(auth_token: 'Incorrect_Auth_Token', username: 'aadmin')

    assert_tutorial_post_rejected(419, attributes)
  end

  def test_post_tutorial_with_empty_auth_token
    attributes = tutorial_attributes(create_tutorial_unit)
    add_auth_header_for(user: User.first)
    header 'auth_token', ''

    assert_tutorial_post_rejected(419, attributes)
  end

  def test_post_tutorial_with_string_unit_id
    assert_invalid_tutorial(400, unit_id: 'string')
    assert_equal 'tutorial[unit_id] is invalid', last_response_body['error']
  end

  def test_post_tutorial_with_string_tutor_id
    assert_invalid_tutorial(400, tutor_id: 'string')
    assert_equal 'tutorial[tutor_id] is invalid', last_response_body['error']
  end

  def test_post_existing_values
    unit = create_tutorial_unit
    attributes = tutorial_attributes(unit)
    add_auth_header_for(user: unit.main_convenor_user)
    assert_tutorial_created(attributes)

    add_auth_header_for(user: create_unit_admin(unit))
    assert_tutorial_post_rejected(400, attributes)
    assert_includes last_response_body['error'], 'Validation failed'
  end

  def test_post_tutorial_with_empty_unit_id
    assert_invalid_tutorial(404, unit_id: '')
    assert_equal 'Unable to find requested Unit', last_response_body['error']
  end

  def test_post_tutorial_with_empty_tutor_id
    assert_invalid_tutorial(404, tutor_id: '')
    assert_equal 'Unable to find requested User', last_response_body['error']
  end

  def test_post_tutorial_with_empty_abbreviation
    assert_invalid_tutorial(400, abbreviation: '')
    assert_includes last_response_body['error'], 'tutorial[abbreviation] is empty'
  end

  def test_post_tutorial_with_empty_meeting_location
    assert_invalid_tutorial(400, meeting_location: '')
    assert_includes last_response_body['error'], 'meeting_location] is empty'
  end

  def test_post_tutorial_with_empty_meeting_day
    assert_invalid_tutorial(400, meeting_day: '')
    assert_includes last_response_body['error'], 'meeting_day] is empty'
  end

  def test_post_tutorial_with_empty_meeting_time
    assert_invalid_tutorial(400, meeting_time: '')
    assert_includes last_response_body['error'], 'meeting_time] is empty'
  end

  def test_tutor_cannot_post_tutorials
    unit = create_tutorial_unit
    attributes = tutorial_attributes(unit)
    add_auth_header_for(user: create_dedicated_tutor(unit))

    assert_tutorial_post_rejected(403, attributes)
  end

  def test_student_cannot_post_tutorials
    unit = create_tutorial_unit(with_student: true)
    add_auth_header_for(user: unit.active_projects.first.student)

    assert_tutorial_post_rejected(403, tutorial_attributes(unit))
  end

  # ####----------PUT tests - Update a tutorial----------#####

  # Testing for successful PUT operations
  def test_admin_can_put_tutorials
    assert_admin_can_update_tutorial
  end

  def test_put_tutorials_with_empty_abbreviation
    assert_admin_can_update_tutorial(abbreviation: '')
  end

  def test_tutorials_put_empty_meeting_location
    assert_admin_can_update_tutorial(meeting_location: '')
  end

  def test_put_tutorials_with_empty_meeting_day
    assert_admin_can_update_tutorial(meeting_day: '')
  end

  def test_tutorials_put_empty_meeting_time
    assert_admin_can_update_tutorial(meeting_time: '')
  end

  # Testing for PUT failures
  def test_put_tutorials_with_empty_auth_token
    attributes = tutorial_attributes(create_tutorial_unit)
    add_auth_header_for(user: User.first)
    header 'auth_token', ''

    assert_tutorial_update_rejected(419, attributes)
  end

  def test_put_tutorials_with_incorrect_auth_token
    attributes = tutorial_attributes(create_tutorial_unit)
    add_auth_header_for(username: 'aadmin', auth_token: 'Incorrect auth token')

    assert_tutorial_update_rejected(419, attributes)
  end

  def test_main_convenor_cannot_replace_tutorials
    unit = create_tutorial_unit
    add_auth_header_for(user: unit.main_convenor_user)

    assert_tutorial_update_rejected(403, tutorial_attributes(unit))
  end

  def test_tutor_cannot_replace_tutorial
    unit = create_tutorial_unit
    attributes = tutorial_attributes(unit)
    add_auth_header_for(user: create_dedicated_tutor(unit))

    assert_tutorial_update_rejected(403, attributes)
  end

  def test_student_cannot_replace_tutorials
    unit = create_tutorial_unit(with_student: true)
    add_auth_header_for(user: unit.active_projects.first.student)

    assert_tutorial_update_rejected(403, tutorial_attributes(unit))
  end

  # ####----------DELETE tests - Delete a tutorial----------#####

  # Testing for successful DELETEs
  def test_admin_delete_tutorial
    # Create a dummy tutorial
    tutorial = create_tutorial_unit.tutorials.first
    unit = tutorial.unit

    # Number of tutorials before DELETE
    number_of_tutorials = Tutorial.all.length

    # Create and add an admin into the unit
    admin = FactoryBot.create(:user, :admin)
    unit.employ_staff admin, Role.admin
    admin.reload

    # Add username and auth_token to Header
    add_auth_header_for(user: admin)

    # perform the delete with an admin auth token
    delete_json "/api/tutorials/#{tutorial.id}"

    # Check that the request succeeds
    assert_equal 200, last_response.status

    # Check there is one less tutorial
    assert_equal number_of_tutorials - 1, Tutorial.all.length

    # Check that you can't find the deleted id
    assert_not Tutorial.exists?(tutorial.id)
  end

  def test_convenor_delete_tutorial
    # Create a dummy tutorial
    tutorial = create_tutorial_unit.tutorials.first
    unit = tutorial.unit

    # Number of tutorials before DELETE
    number_of_tutorials = Tutorial.all.length

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.main_convenor_user)

    # perform the delete with an admin auth token
    delete_json "/api/tutorials/#{tutorial.id}"

    # Check that the request succeeds
    assert_equal 200, last_response.status

    # Check there is one less tutorial
    assert_equal number_of_tutorials - 1, Tutorial.all.length

    # Check that you can't find the deleted id
    assert_not Tutorial.exists?(tutorial.id)
  end

  def test_cannot_delete_tutorial_with_groups
    unit = create_tutorial_unit
    tutorial = unit.tutorials.first
    group_set = FactoryBot.create(:group_set, unit: unit)
    FactoryBot.create(:group, group_set: group_set, tutorial: tutorial)

    add_auth_header_for(user: unit.main_convenor_user)
    delete_json "/api/tutorials/#{tutorial.id}"

    assert_equal 422, last_response.status
    assert_equal 'Cannot delete tutorial with groups', last_response_body['error']
    assert Tutorial.exists?(tutorial.id)
  end

  def test_cannot_delete_tutorial_with_active_enrolments
    unit = create_tutorial_unit(with_student: true)
    tutorial = unit.tutorials.first

    add_auth_header_for(user: unit.main_convenor_user)
    delete_json "/api/tutorials/#{tutorial.id}"

    assert_equal 422, last_response.status
    assert_equal 'Cannot delete tutorial with enrolments', last_response_body['error']
    assert Tutorial.exists?(tutorial.id)
  end

  def test_cannot_delete_tutorial_with_active_enrolments_and_groups
    unit = create_tutorial_unit(with_student: true)
    tutorial = unit.tutorials.first
    group_set = FactoryBot.create(:group_set, unit: unit)
    FactoryBot.create(:group, group_set: group_set, tutorial: tutorial)

    add_auth_header_for(user: unit.main_convenor_user)
    delete_json "/api/tutorials/#{tutorial.id}"

    assert_equal 422, last_response.status
    assert_equal 'Cannot delete tutorial with enrolments and Cannot delete tutorial with groups', last_response_body['error']
    assert Tutorial.exists?(tutorial.id)
  end

  # Testing for DELELTE failures
  def test_tutor_cannot_delete_tutorial
    # Create a dummy tutorial
    tutorial = create_tutorial_unit.tutorials.first
    unit = tutorial.unit

    # Number of tutorials before DELETE
    number_of_tutorials = Tutorial.all.length

    # Create and add an admin into the unit
    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff tutor, Role.tutor
    tutor.reload

    # Add username and auth_token to Header
    add_auth_header_for(user: tutor)

    # perform the delete with an admin auth token
    delete_json "/api/tutorials/#{tutorial.id}"

    # Check that the request succeeds
    assert_equal 403, last_response.status

    # Check there is no less tutorial
    assert_equal number_of_tutorials, Tutorial.all.length

    # Check that you can still find the deleted id
    assert Tutorial.exists?(tutorial.id)
  end

  def test_delete_tutorials_with_string_tutorial_id
    # Set a string tutorial id
    tutorial_id = 'string'

    # Number of tutorials before DELETE
    number_of_tutorials = Tutorial.all.length

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # perform the post
    delete_json "/api/tutorials/#{tutorial_id}"

    # Check number of tutorials does not change
    assert_equal number_of_tutorials, Tutorial.all.length

    # Check on error of incorrect tutorial ID
    assert_equal 404, last_response.status
    assert last_response.body.include?('No route'), last_response.body
  end

  def test_delete_tutorials_with_empty_auth_token
    # Create a dummy tutorial
    tutorial = create_tutorial_unit.tutorials.first

    # Number of tutorials before DELETE
    number_of_tutorials = Tutorial.all.length

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # Override header for empty auth_token
    header 'auth_token', ''

    # perform the delete with empty auth token
    delete_json "/api/tutorials/#{tutorial.id}"

    # Check authentication error
    assert_equal 419, last_response.status

    # Check number of tutorials does not change
    assert_equal number_of_tutorials, Tutorial.all.length

    # Check that you still can find the deleted id
    assert Tutorial.exists?(tutorial.id)
  end

  def test_delete_tutorials_with_incorrect_auth_token
    # Create a dummy tutorial
    tutorial = create_tutorial_unit.tutorials.first

    # Add username and auth_token to Header
    add_auth_header_for(username: 'aadmin', auth_token: 'incorrect_auth_token')

    # Number of tutorials before DELETE
    number_of_tutorials = Tutorial.all.length

    # perform the delete with incorrect auth token
    delete_json "/api/tutorials/#{tutorial.id}"

    # Check authentication error
    assert_equal 419, last_response.status

    # Check number of tutorials does not change
    assert_equal number_of_tutorials, Tutorial.all.length

    # Check that you still can find the deleted id
    assert Tutorial.exists?(tutorial.id)
  end

  def test_student_cannot_delete_tutorial
    # The student belongs to the unit, but the tutorial being deleted has no enrolments.
    tutorial = FactoryBot.create(:tutorial, unit: create_tutorial_unit(with_student: true))

    # Number of tutorials before deletion
    number_of_tutorials = Tutorial.count

    # Student in the tutorial unit to perform the DELETE
    student = tutorial.unit.active_projects.first.student

    # Add username and auth_token to Header
    add_auth_header_for(user: student)

    # perform the delete with a unit student auth token
    delete_json "/api/tutorials/#{tutorial.id}"

    # check if the delete does not get through
    assert_equal 403, last_response.status

    # check if the number of tutorials is still the same
    assert_equal Tutorial.count, number_of_tutorials

    # Check that you still can find the deleted id
    assert Tutorial.exists?(tutorial.id)
  end

  def test_student_change_tutorial
    unit = create_tutorial_unit(with_student: true, tutorials: 2)

    project = unit.projects.first

    data_to_put = {
      id: project.id,
      submitted_grade: 2
    }

    user = project.student
    tutorial = unit.tutorials.last

    add_auth_header_for user: user

    post_json "/api/units/#{unit.id}/tutorials/#{tutorial.abbreviation}/enrolments/#{project.id}", data_to_put

    assert_equal 201, last_response.status

    assert project.enrolled_in? tutorial

    tutorial = unit.tutorials.first
    unit.allow_student_change_tutorial = false
    unit.save

    post_json "/api/units/#{unit.id}/tutorials/#{tutorial.abbreviation}/enrolments/#{project.id}", data_to_put

    assert_equal 403, last_response.status

    assert_not project.enrolled_in? tutorial
  end

  def test_post_tutorial_with_no_tutorial_stream
    assert_invalid_tutorial(400, tutorial_stream_abbr: '')
    assert_includes last_response_body['error'], 'tutorial[tutorial_stream_abbr] is empty'
  end

  def test_post_tutorial_with_invalid_tutorial_stream
    assert_invalid_tutorial(404, tutorial_stream_abbr: 'non-existing-tutorial-stream')
    assert_includes last_response_body['error'], 'Unable to find requested TutorialStream'
  end

  private

  def tutorial_attributes(unit, tutorial_stream_abbr: nil, **overrides)
    {
      unit_id: unit.id,
      tutor_id: unit.tutors.first.id,
      campus_id: FactoryBot.create(:campus).id,
      capacity: 10,
      abbreviation: 'LA011',
      meeting_location: 'LAB34',
      meeting_day: 'Tuesday',
      meeting_time: '18:00',
      tutorial_stream_abbr: tutorial_stream_abbr || FactoryBot.create(:tutorial_stream, unit: unit).abbreviation
    }.merge(overrides)
  end

  def create_unit_admin(unit)
    admin = FactoryBot.create(:user, :admin)
    unit.employ_staff(admin, Role.admin)
    admin.reload
  end

  def create_dedicated_tutor(unit)
    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)
    tutor.reload
  end

  def assert_tutorial_created(attributes)
    assert_difference 'Tutorial.count', 1 do
      post_json '/api/tutorials', tutorial: attributes
    end
    assert_equal 201, last_response.status
  end

  def assert_invalid_tutorial(status, **overrides)
    unit = create_tutorial_unit
    add_auth_header_for(user: unit.main_convenor_user)

    assert_tutorial_post_rejected(status, tutorial_attributes(unit, **overrides))
  end

  def assert_tutorial_post_rejected(status, attributes)
    assert_no_difference 'Tutorial.count' do
      post_json '/api/tutorials', tutorial: attributes
    end
    assert_equal status, last_response.status
  end

  def assert_tutorial_update_rejected(status, attributes)
    # The existing tutorial belongs to a different unit than the submitted attributes.
    tutorial = create_tutorial_unit.tutorials.first
    put_json "/api/tutorials/#{tutorial.id}", tutorial: attributes

    assert_equal status, last_response.status
  end

  def assert_admin_can_update_tutorial(**overrides)
    tutorial = create_tutorial_unit.tutorials.first
    unit = create_tutorial_unit
    attributes = tutorial_attributes(unit, id: tutorial.id, **overrides)
    add_auth_header_for(user: create_unit_admin(unit))

    put_json "/api/tutorials/#{tutorial.id}", tutorial: attributes

    assert_equal 200, last_response.status
    assert_tutorial_model_response last_response_body, tutorial.reload
    assert_tutorial_model_response last_response_body, attributes
  end

  def create_tutorial_unit(with_student: false, tutorials: 1)
    FactoryBot.create(:unit, :single_student, with_students: with_student, tutorials: tutorials, task_count: 0, outcome_count: 0)
  end

  private

  def create_searchable_room(campus)
    building = campus.buildings.create!(code: 'Building 94', full_name: 'Alan Finkel Building')
    floor = building.building_floors.create!(code: 'LG', display_name: 'Lower Ground', level: -1)
    floor.rooms.create!(room_code: 'LG02')
  end
end
