require 'test_helper'
require 'date'

class UnitsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  # --------------------------------------------------------------------------- #
  # --- Endpoint testing for:
  # ------- /api/units.json
  # ------- POST GET PUT

  # --------------------------------------------------------------------------- #
  # POST tests

  # Test POST for creating new unit
  def test_units_post
    data_to_post = {
      unit: {
        name: 'Intro to Social Skills',
        code: 'JRRW40003',
        start_date: '2016-05-14',
        end_date: '2017-05-14'
      }
    }
    expected_unit = data_to_post[:unit]
    unit_count = Unit.all.length

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # The post that we will be testing.
    post_json '/api/units.json', data_to_post

    # Check to see if the unit's name matches what was expected
    actual_unit = last_response_body

    assert_equal expected_unit[:name], actual_unit['name']
    assert_equal expected_unit[:code], actual_unit['code']
    assert_equal expected_unit[:start_date], actual_unit['start_date']
    assert_equal expected_unit[:end_date], actual_unit['end_date']

    assert_equal unit_count + 1, Unit.all.count
    assert_equal expected_unit[:name], Unit.last.name
  end

  # Test POST for creating new unit
  def test_units_post_other_main_convenor
    convenor = FactoryBot.create(:user, :convenor)
    data_to_post = {
      unit: {
        name: 'Intro to Social Skills',
        code: 'JRRW40003',
        start_date: '2016-05-14',
        end_date: '2017-05-14',
        main_convenor_user_id: convenor.id
      }
    }
    expected_unit = data_to_post[:unit]
    unit_count = Unit.all.length

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # The post that we will be testing.
    post_json '/api/units.json', data_to_post

    assert_equal 201, last_response.status, last_response_body

    # Check to see if the unit's name matches what was expected
    actual_unit = last_response_body

    assert_equal expected_unit[:name], actual_unit['name']
    assert_equal expected_unit[:code], actual_unit['code']
    assert_equal expected_unit[:start_date], actual_unit['start_date']
    assert_equal expected_unit[:end_date], actual_unit['end_date']

    assert_equal unit_count + 1, Unit.all.count
    assert_equal expected_unit[:name], Unit.last.name

    assert_equal convenor.id, Unit.last.main_convenor_user.id
  end

  # Test POST for creating new unit - but with student main convenor
  def test_units_post_other_main_convenor_not_permitted
    data_to_post = {
      unit: {
        name: 'Intro to Social Skills',
        code: 'JRRW40003',
        start_date: '2016-05-14',
        end_date: '2017-05-14',
        main_convenor_user_id: User.where(role: Role.student).first.id
      }
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # The post that we will be testing.
    post_json '/api/units.json', data_to_post
    assert_equal 403, last_response.status, last_response_body
  end

  # Test POST for creating new unit
  def test_units_post_other_main_convenor_not_permitted_for_student
    data_to_post = {
      unit: {
        name: 'Intro to Social Skills',
        code: 'JRRW40003',
        start_date: '2016-05-14',
        end_date: '2017-05-14',
        main_convenor_user_id: User.where(role: Role.convenor).first.id
      }
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.where(role: Role.student).first)

    # The post that we will be testing.
    post_json '/api/units.json', data_to_post
    assert_equal 403, last_response.status, last_response_body
  end

  def test_global_observer_convenor_can_create_unit_and_employ_self
    observer = FactoryBot.create(:user, :convenor, observe_all_units: true)
    unit_count = Unit.count
    staff_count = UnitRole.count

    add_auth_header_for(user: observer)
    post_json '/api/units', { unit: create_unit }

    assert_equal 201, last_response.status, last_response_body
    assert_equal unit_count + 1, Unit.count
    assert_equal staff_count + 1, UnitRole.count

    unit = Unit.find(last_response_body['id'])
    assert_equal observer, unit.main_convenor_user
    assert_equal Role.convenor, unit.unit_role_for(observer).role
  end

  def test_rollover_employs_requesting_convenor_without_copying_other_staff
    unit = FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0, tutorials: 0, staff_count: 0)
    main_convenor = unit.main_convenor_user
    requesting_convenor = FactoryBot.create(:user, :convenor)
    other_convenor = FactoryBot.create(:user, :convenor)
    unit.employ_staff(requesting_convenor, Role.convenor)
    unit.employ_staff(other_convenor, Role.convenor)
    teaching_period = FactoryBot.create(:teaching_period)

    add_auth_header_for(user: requesting_convenor)
    post_json "/api/units/#{unit.id}/rollover", { teaching_period_id: teaching_period.id }

    assert_equal 201, last_response.status, last_response_body
    rolled_unit = Unit.find(last_response_body['id'])
    assert_equal main_convenor, rolled_unit.main_convenor_user
    assert_equal [main_convenor.id, requesting_convenor.id].sort, rolled_unit.convenors.pluck(:user_id).sort
    assert_equal Role.convenor, rolled_unit.role_for(requesting_convenor)
    assert_equal Role.convenor.name, last_response_body['my_role']
  end

  def test_tutor_cannot_rollover_unit
    unit = FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 0, tutorials: 0)
    tutor = FactoryBot.create(:user, :tutor)
    unit.employ_staff(tutor, Role.tutor)
    teaching_period = FactoryBot.create(:teaching_period)
    unit_count = Unit.count

    add_auth_header_for(user: tutor)
    post_json "/api/units/#{unit.id}/rollover", { teaching_period_id: teaching_period.id }

    assert_equal 403, last_response.status, last_response_body
    assert_equal 'Not authorised to rollover a unit', last_response_body['error']
    assert_equal unit_count, Unit.count
  end

  def create_unit
    {
      name: 'Intro to Social Skills',
      code: 'JRRW40003',
      start_date: '2016-05-14T00:00:00.000Z',
      end_date: '2017-05-14T00:00:00.000Z'
    }
  end

  def test_post_create_unit_custom_token(token = 'abcdef')
    count = Unit.all.length
    unit = create_unit

    data_to_post = {
      unit: unit
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first, auth_token: token)

    # Override the header for empty auth_token
    if token == ''
      header 'auth_token', ''
    end

    post_json '/api/units', data_to_post
    # Successful assertion of same length again means no record was created
    assert_equal count, Unit.all.length
    assert_equal 419, last_response.status
  end

  def test_post_create_unit_empty_token
    test_post_create_unit_custom_token ''
  end

  def test_add_tutorial_to_unit
    unit = FactoryBot.create :unit, with_students: false, stream_count: 0
    count_tutorials = Tutorial.all.length
    tutorial_stream = FactoryBot.create(:tutorial_stream, unit: unit)

    tutorial = {
      unit_id: unit.id,
      tutor_id: unit.main_convenor_user.id,
      campus_id: Campus.first.id,
      capacity: 10,
      abbreviation: 'LA011',
      meeting_location: 'LAB34',
      meeting_day: 'Tuesday',
      meeting_time: '18:00',
      tutorial_stream_abbr: tutorial_stream.abbreviation
    }

    data_to_post = {
      tutorial: tutorial
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.main_convenor_user)

    # perform the post
    post_json '/api/tutorials', data_to_post
    assert_equal 201, last_response.status, last_response_body
    # Check there is a new tutorial
    assert_equal count_tutorials + 1, Tutorial.all.length, last_response_body
    assert_json_matches_model tutorial, last_response_body, %w[abbreviation capacity meeting_location meeting_day meeting_time]

    unit.destroy
  end

  # End POST tests
  # --------------------------------------------------------------------------- #

  # --------------------------------------------------------------------------- #
  # GET tests

  # Test GET for getting all units
  def test_units_get
    # Add username and auth_token to Header - aadmin
    add_auth_header_for(user: User.first)

    get '/api/units'

    actual_unit = last_response_body[0]
    expected_unit = Unit.first
    assert_equal expected_unit.name, actual_unit['name'], last_response_body
    assert_equal expected_unit.code, actual_unit['code']
    assert_equal expected_unit.start_date.to_date, actual_unit['start_date'].to_date
    assert_equal expected_unit.end_date.to_date, actual_unit['end_date'].to_date

    # Check last unit in Units (created in seed.db)
    actual_unit = last_response_body[1]
    expected_unit = Unit.find(2)

    assert_equal expected_unit.name, actual_unit['name']
    assert_equal expected_unit.code, actual_unit['code']
    assert_equal expected_unit.start_date.to_date, actual_unit['start_date'].to_date
    assert_equal expected_unit.end_date.to_date, actual_unit['end_date'].to_date
  end

  def test_global_observer_reads_all_units_and_explicit_staff_role_takes_precedence
    observer = FactoryBot.create(:user, :convenor, observe_all_units: true)
    existing_unit = FactoryBot.create(:unit, with_students: true, task_count: 1, group_sets: 1)

    new_unit = FactoryBot.create(:unit, with_students: false, task_count: 0, active: false)

    add_auth_header_for(user: observer)
    get '/api/units', { include_in_active: true }
    assert_equal 200, last_response.status
    assert_includes last_response_body.map { |row| row['id'] }, existing_unit.id
    assert_includes last_response_body.map { |row| row['id'] }, new_unit.id

    get "/api/units/#{existing_unit.id}"
    assert_equal 200, last_response.status
    assert_equal 'Convenor', last_response_body['my_role']

    get '/api/students', { unit_id: existing_unit.id }
    assert_equal 200, last_response.status

    get "/api/units/#{existing_unit.id}/tasks/inbox"
    assert_equal 200, last_response.status

    project = existing_unit.active_projects.first
    task_definition = existing_unit.task_definitions.first
    task = project.task_for_task_definition(task_definition)
    task.save! if task.new_record?
    get "/api/projects/#{project.id}/task_def_id/#{task_definition.id}/submission_details"
    assert_equal 200, last_response.status

    get "/api/units/#{existing_unit.id}/stats/task_completion_stats"
    assert_equal 200, last_response.status

    get "/api/units/#{existing_unit.id}/marking_sessions"
    assert_equal 200, last_response.status

    get "/api/units/#{existing_unit.id}/group_sets/#{existing_unit.group_sets.first.id}/groups/csv"
    assert_equal 200, last_response.status

    get "/api/units/#{existing_unit.id}/outcomes/csv"
    assert_equal 200, last_response.status

    get "/api/units/#{existing_unit.id}/feedback_chips/csv"
    assert_equal 200, last_response.status

    get "/api/units/#{existing_unit.id}/content/sites"
    assert_equal 200, last_response.status

    put_json "/api/units/#{existing_unit.id}", { unit: { name: 'Changed name' } }
    assert_equal 403, last_response.status

    put_json "/api/projects/#{project.id}", { enrolled: false }
    assert_equal 403, last_response.status
    assert project.reload.enrolled?

    unit_role = existing_unit.employ_staff(observer, Role.convenor)
    unit_role.update!(observer_only: true)
    get "/api/units/#{existing_unit.id}"
    assert_equal 200, last_response.status
    get "/api/units/#{existing_unit.id}/outcomes/csv"
    assert_equal 200, last_response.status
    put_json "/api/units/#{existing_unit.id}", { unit: { name: 'Changed name' } }
    assert_equal 403, last_response.status

    unit_role.update!(observer_only: false)
    get "/api/units/#{existing_unit.id}"
    assert_equal 200, last_response.status
    assert_equal 'Convenor', last_response_body['my_role']

    put_json "/api/units/#{existing_unit.id}", { unit: { name: 'Changed name' } }
    assert_equal 200, last_response.status

    put_json "/api/units/#{new_unit.id}", { unit: { name: 'Changed name' } }
    assert_equal 403, last_response.status
  end

  def test_permissions_on_get
    aadmin = User.find_by(username: 'aadmin')
    aauditor = FactoryBot.create :user, :auditor
    aconvenor = User.find_by(username: 'aconvenor')
    atutor = User.find_by(username: 'atutor')
    astudent = User.find_by(username: 'astudent')

    Doubtfire::Application.config.auditor_unit_access_years = 2.years

    # Test auditor can get all - except old
    start_before = DateTime.now - Doubtfire::Application.config.auditor_unit_access_years - 1.year
    start_inside = DateTime.now - Doubtfire::Application.config.auditor_unit_access_years + 1.week

    end_inside = DateTime.now - 1.week
    end_after = DateTime.now + 1.week

    test_unit_before = FactoryBot.create :unit, start_date: start_before, end_date: end_inside, with_students: false, task_count: 0
    test_unit_inside = FactoryBot.create :unit, start_date: start_inside, end_date: end_inside, with_students: false, task_count: 0
    test_unit_after = FactoryBot.create :unit, start_date: start_inside, end_date: end_after, with_students: false, task_count: 0

    total_units = Unit.count

    # Test admin can get all
    add_auth_header_for(user: aadmin)
    get '/api/units', { include_in_active: true }
    assert_equal 200, last_response.status
    assert_equal total_units, last_response_body.count

    assert last_response_body.map { |r| r['id'] }.include? test_unit_inside.id
    assert last_response_body.map { |r| r['id'] }.include? test_unit_before.id
    assert last_response_body.map { |r| r['id'] }.include? test_unit_after.id

    add_auth_header_for(user: aauditor)
    get '/api/units', { include_in_active: true }
    assert_equal 200, last_response.status

    assert last_response_body.map { |r| r['id'] }.include? test_unit_inside.id
    assert_not last_response_body.map { |r| r['id'] }.include? test_unit_before.id
    assert_not last_response_body.map { |r| r['id'] }.include? test_unit_after.id

    # Test convenor can not get all
    add_auth_header_for(user: aconvenor)
    get '/api/units'
    assert_equal 200, last_response.status

    # Test tutor can not get all
    add_auth_header_for(user: atutor)
    get '/api/units'
    assert_equal 403, last_response.status

    # Test students cannot get all
    add_auth_header_for(user: astudent)
    get '/api/units'
    assert_equal 403, last_response.status

    # Test no auth cannot get all
    clear_auth_header
    get '/api/units'
    assert_equal 419, last_response.status
  end

  # Test GET for getting a specific unit by id
  def test_units_get_by_id
    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # Test getting the first unit with id of 1
    get '/api/units/1'

    actual_unit = last_response_body
    expected_unit = Unit.find(1)

    # Check to see if the first unit's match
    assert_equal actual_unit['name'], expected_unit.name
    assert_equal actual_unit['code'], expected_unit.code
    assert_equal actual_unit['start_date'].to_date, expected_unit.start_date.to_date
    assert_equal actual_unit['end_date'].to_date, expected_unit.end_date.to_date

    # Get response back from getting a unit by id
    # Test getting the first unit with id of 2
    get '/api/units/2'

    actual_unit = last_response_body
    expected_unit = Unit.find(2)
  end

  def test_unit_output
    expected_unit = FactoryBot.create :unit, group_sets: 1, groups: [{ gs: 0, students: 2 }]

    # Add username and auth_token to Header
    add_auth_header_for(user: expected_unit.main_convenor_user)

    # Get the unit...
    get "/api/units/#{expected_unit.id}"

    actual_unit = last_response_body

    # Check to see if the first unit's match
    assert_equal actual_unit['start_date'].to_date, expected_unit.start_date.to_date
    assert_equal actual_unit['end_date'].to_date, expected_unit.end_date.to_date

    keys = %w[code id name main_convenor_id description active auto_apply_extension_before_deadline send_notifications generate_weekly_summaries enable_sync_enrolments enable_sync_timetable draft_task_definition_id allow_student_extension_requests extension_weeks_on_resubmit_request allow_student_change_tutorial]

    assert actual_unit.key?("my_role"), actual_unit.inspect
    assert_equal expected_unit.role_for(expected_unit.main_convenor_user).name, actual_unit["my_role"]

    if expected_unit.teaching_period_id.nil?
      assert_nil actual_unit["teaching_period_id"], actual_unit.inspect
    else
      assert_equal expected_unit.teaching_period_id, actual_unit["teaching_period_id"], actual_unit.inspect
    end

    assert_json_matches_model expected_unit, actual_unit, keys

    assert actual_unit.key?("tutorial_streams"), actual_unit.inspect
    assert actual_unit.key?("tutorials"), actual_unit.inspect
    # assert actual_unit.key?("tutorial_enrolments"), actual_unit.inspect
    assert actual_unit.key?("task_definitions"), actual_unit.inspect
    # TODO: expand tests to check details returned

    assert actual_unit.key?("staff"), actual_unit.inspect
    assert_equal expected_unit.staff.count, actual_unit["staff"].count, actual_unit["staff"].inspect
    actual_unit["staff"].each do |staff|
      ur = UnitRole.find(staff['id'])

      keys = %w[id role user observer_only mentor_id can_mark_overflow_tasks]
      # Check to ensure tutor_note_count is only exposed to the current user's unit role
      keys << 'tutor_note_count' if ur.unit.unit_role_for(expected_unit.main_convenor_user).id == ur.id

      assert_json_limit_keys_to_exactly keys, staff
      assert_equal ur.id, staff['id']
      assert_equal ur.role.name, staff['role']
      assert_equal ur.user.id, staff['user']['id']
      assert_equal ur.user.first_name, staff['user']['first_name']
      assert_equal ur.user.last_name, staff['user']['last_name']
      assert_equal ur.user.email, staff['user']['email']
    end

    assert actual_unit.key?("group_sets"), actual_unit.inspect
    assert_equal expected_unit.group_sets.count, actual_unit["group_sets"].count, actual_unit["group_sets"].inspect
    actual_unit["group_sets"].each do |gs|
      keys = %w[id name allow_students_to_create_groups allow_students_to_manage_groups keep_groups_in_same_class capacity locked]
      assert_json_limit_keys_to_exactly keys, gs
      assert_json_matches_model GroupSet.find(gs['id']), gs, keys
    end

    assert actual_unit.key?("ilos"), actual_unit.inspect
    assert_equal expected_unit.learning_outcomes.count, actual_unit["ilos"].count, actual_unit["ilos"].inspect
    actual_unit["ilos"].each do |outcome|
      keys = %w[id context_type context_id abbreviation short_description full_outcome_description]
      assert_json_matches_model LearningOutcome.find(outcome['id']), outcome, keys
    end

    assert actual_unit.key?("groups"), actual_unit.inspect
    assert_equal expected_unit.groups.count, actual_unit["groups"].count, actual_unit["groups"].inspect
    actual_unit["groups"].each do |group|
      keys = %w[id name tutorial_id group_set_id student_count capacity_adjustment locked]
      assert_json_limit_keys_to_exactly keys, group
      assert_json_matches_model Group.find(group['id']), group, keys
    end
  end

  def test_unit_details_match_model_queries
    unit = FactoryBot.create :unit, staff_count: 2, tutorials: 2, task_count: 4, group_sets: 1, groups: [{ gs: 0, students: 2 }]

    # Shared start date so order falls to abbreviation, which MySQL compares case-insensitively
    start_date = unit.start_date + 2.weeks
    third_td = FactoryBot.create :task_definition, unit: unit, abbreviation: 'C-UPPER', start_date: start_date
    first_td = FactoryBot.create :task_definition, unit: unit, abbreviation: 'b-lower', start_date: start_date
    second_td = FactoryBot.create :task_definition, unit: unit, abbreviation: 'A-UPPER', start_date: start_date
    accented_td = FactoryBot.create :task_definition, unit: unit, abbreviation: 'é-LOWER', start_date: start_date
    z_td = FactoryBot.create :task_definition, unit: unit, abbreviation: 'z-UPPER', start_date: start_date
    TaskDefinitionGradeDueDate.create!(task_definition: first_td, target_grade: 3, target_due_date: first_td.target_date)
    TaskDefinitionGradeDueDate.create!(task_definition: first_td, target_grade: 1, target_due_date: first_td.target_date)

    convenor = unit.main_convenor_user
    add_auth_header_for(user: convenor)
    get "/api/units/#{unit.id}"
    assert_equal 200, last_response.status, last_response.body
    actual_unit = last_response_body

    expected_order = unit.ordered_task_definitions.map(&:id)
    assert_equal(expected_order, actual_unit['task_definitions'].map { |td| td['id'] })
    assert_equal [second_td.id, first_td.id, third_td.id, accented_td.id, z_td.id],
                 expected_order & [first_td.id, second_td.id, third_td.id, accented_td.id, z_td.id]

    first_td_json = actual_unit['task_definitions'].find { |td| td['id'] == first_td.id }
    assert_equal(first_td.reload.grade_due_date_overrides.map { |due| due[:target_grade] },
                 first_td_json['grade_due_dates'].map { |due| due['target_grade'] })

    assert_equal unit.staff.map(&:id).sort, actual_unit['staff'].map { |staff| staff['id'] }.sort
    my_unit_role = unit.unit_role_for(convenor)
    actual_unit['staff'].each do |staff|
      assert_equal UnitRole.find(staff['id']).role.name, staff['role']
      assert_equal staff['id'] == my_unit_role.id, staff.key?('tutor_note_count'), staff.inspect
    end

    assert_equal unit.tutorials.count, actual_unit['tutorials'].count
    actual_unit['tutorials'].each do |tutorial|
      assert_equal Tutorial.find(tutorial['id']).num_students, tutorial['num_students'], tutorial.inspect
    end
    assert(actual_unit['tutorials'].any? { |tutorial| tutorial['num_students'].positive? })

    assert_equal unit.groups.count, actual_unit['groups'].count
    actual_unit['groups'].each do |group|
      assert_equal Group.find(group['id']).student_count, group['student_count'], group.inspect
    end
    assert(actual_unit['groups'].any? { |group| group['student_count'].positive? })

    assert_ilos_match unit.learning_outcomes, actual_unit['ilos']
    actual_unit['task_definitions'].each do |td|
      assert_ilos_match TaskDefinition.find(td['id']).learning_outcomes, td['ilos']
    end
    assert(actual_unit['task_definitions'].flat_map { |td| td['ilos'] }.any? { |ilo| ilo['linked_outcome_ids'].any? })

    add_auth_header_for(user: unit.active_projects.first.student)
    get "/api/units/#{unit.id}"
    assert_equal 200, last_response.status, last_response.body
    assert(last_response_body['staff'].none? { |staff| staff.key?('tutor_note_count') })
  end

  def test_unit_details_include_prerequisites_for_each_task
    unit = FactoryBot.create(:unit, student_count: 1, task_count: 0)
    prerequisite, dependent = FactoryBot.create_list(:task_definition, 2, unit: unit, target_grade: 0)
    dependent.task_prerequisites.create!(prerequisite: prerequisite, task_status_id: TaskStatus.discuss.id)

    add_auth_header_for(user: unit.active_projects.first.student)
    get "/api/units/#{unit.id}"
    assert_equal 200, last_response.status, last_response.body
    definitions = last_response_body['task_definitions'].index_by { |td| td['id'] }
    assert_equal [], definitions[prerequisite.id]['task_prerequisites']

    get "/api/units/#{unit.id}/task_definitions/#{dependent.id}/prerequisites"
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'discuss', last_response_body.first['task_status']
    assert_equal last_response_body, definitions[dependent.id]['task_prerequisites']
  end

  def test_unit_details_match_content_links_using_database_collation
    unit = FactoryBot.create :unit, with_students: false, task_count: 0
    task_definition = FactoryBot.create :task_definition, unit: unit, abbreviation: 'café'

    Tempfile.create(['unit-content-links', '.zip']) do |archive|
      Zip::File.open(archive.path, create: true) do |zip|
        zip.get_output_stream('index.html') { |stream| stream.write('<h1>Unit content</h1>') }
      end
      site = unit.unit_content_sites.create!(
        name: 'Course site', original_filename: 'course site.zip', archive_path: archive.path, root_dir: '/'
      )
      content_link = unit.unit_content_links.create!(
        unit_content_site: site, context_type: 'task_definition', context_key: 'cafe', route: '/index.html'
      )
      resource_link = unit.unit_content_links.create!(
        unit_content_site: site, context_type: 'task_definition_resource', context_key: 'cafe', route: '/index.html'
      )

      add_auth_header_for(user: unit.main_convenor_user)
      get "/api/units/#{unit.id}"
      assert_equal 200, last_response.status, last_response.body

      actual_task = last_response_body['task_definitions'].find { |task| task['id'] == task_definition.id }
      assert actual_task['has_content_link']
      assert_equal content_link.id, actual_task['content_link']['id']
      assert actual_task['has_task_resource_link']
      assert_equal resource_link.id, actual_task['task_resource_link']['id']
    end
  end

  def assert_ilos_match(outcomes, actual_ilos)
    assert_equal outcomes.map(&:id).sort, actual_ilos.map { |ilo| ilo['id'] }.sort
    actual_ilos.each do |ilo|
      assert_equal LearningOutcome.find(ilo['id']).linked_outcomes.pluck(:id).sort, ilo['linked_outcome_ids'].sort
    end
  end

  def test_units_get_has_streams
    expected_unit = FactoryBot.create(:unit, with_students: false, stream_count: 2)

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # Get the unit...
    get "/api/units/#{expected_unit.id}"

    actual_unit = last_response_body

    # Check to see if the first unit's match
    assert_equal actual_unit['name'], expected_unit.name
    assert_equal actual_unit['code'], expected_unit.code
    assert_equal actual_unit['start_date'].to_date, expected_unit.start_date.to_date
    assert_equal actual_unit['end_date'].to_date, expected_unit.end_date.to_date

    assert_equal 2, actual_unit['tutorial_streams'].count, actual_unit.inspect

    expected_unit = FactoryBot.create(:unit, with_students: false, stream_count: 3)

    # Get the unit...
    get "/api/units/#{expected_unit.id}"

    actual_unit = last_response_body

    # Check to see if the first unit's match
    assert_equal actual_unit['name'], expected_unit.name
    assert_equal actual_unit['code'], expected_unit.code
    assert_equal actual_unit['start_date'].to_date, expected_unit.start_date.to_date
    assert_equal actual_unit['end_date'].to_date, expected_unit.end_date.to_date

    assert_equal 3, actual_unit['tutorial_streams'].count
  end

  # Test GET for getting the unit details of current user
  def test_units_current
    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    get '/api/units'
    assert_equal 200, last_response.status
  end

  # Test PUT for updating unit details with valid id
  def test_units_put
    original = FactoryBot.create(:unit, with_students: false)

    unit = {}
    unit['name'] = 'Intro to python'
    unit['code'] = 'JRSW40004'
    unit['description'] = 'new language'
    unit['start_date'] = '2018-12-14T00:00:00.000Z'
    unit['end_date'] = '2019-05-14T00:00:00.000Z'
    unit['active'] = false
    unit['auto_apply_extension_before_deadline'] = false
    unit['send_notifications'] = false
    unit['generate_weekly_summaries'] = false

    data_to_put = {
      unit: unit
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: original.main_convenor_user)

    put_json "/api/units/#{original.id}", data_to_put
    assert_equal 200, last_response.status

    assert_json_matches_model original.reload, unit, %w[name code description start_date end_date active auto_apply_extension_before_deadline send_notifications generate_weekly_summaries]
  end

  def test_units_put_rejects_unsupported_name_and_code_characters
    unit = FactoryBot.create(:unit, with_students: false, name: 'Original-Unit #1 (Core)', code: 'ABC1001-ABC1002')
    add_auth_header_for(user: unit.main_convenor_user)

    ['={', 'Unit+Name', 'Unit@Name'].each do |name|
      put_json "/api/units/#{unit.id}", { unit: { name: name } }

      assert_equal 400, last_response.status, last_response_body
      assert_equal 'Original-Unit #1 (Core)', unit.reload.name
    end

    put_json "/api/units/#{unit.id}", { unit: { code: 'ABC1001-ABC1002=' } }

    assert_equal 400, last_response.status, last_response_body
    assert_equal 'ABC1001-ABC1002', unit.reload.code
  end

  def test_units_put_allows_hash_in_unit_code
    unit = FactoryBot.create(:unit, with_students: false, code: 'ABC1001-ABC1002')
    add_auth_header_for(user: unit.main_convenor_user)

    put_json "/api/units/#{unit.id}", { unit: { code: 'ABC1001-ABC1002C#' } }

    assert_equal 200, last_response.status, last_response_body
    assert_equal 'ABC1001-ABC1002C#', unit.reload.code
  end

  def test_system_administrator_enrolled_as_student_can_update_unit
    unit = FactoryBot.create(:unit, with_students: false)
    administrator = FactoryBot.create(:user, :admin)
    unit.enrol_student(administrator, Campus.first)

    assert_equal Role.student, unit.role_for(administrator)

    add_auth_header_for(user: administrator)
    put_json "/api/units/#{unit.id}", { unit: { name: 'Updated by student administrator' } }

    assert_equal 200, last_response.status, last_response_body
    assert_equal 'Updated by student administrator', unit.reload.name
  end

  def test_system_administrator_employed_as_tutor_can_update_unit
    unit = FactoryBot.create(:unit, with_students: false)
    administrator = FactoryBot.create(:user, :admin)
    unit.employ_staff(administrator, Role.tutor)

    assert_equal Role.tutor, unit.role_for(administrator)

    add_auth_header_for(user: administrator)
    put_json "/api/units/#{unit.id}", { unit: { name: 'Updated by tutor administrator' } }

    assert_equal 200, last_response.status, last_response_body
    assert_equal 'Updated by tutor administrator', unit.reload.name
  end

  # Test PUT for updating unit details with empty name
  def test_put_update_unit_empty_name
    unit = Unit.first
    unit[:name] = ''

    data_to_put = {
      unit: unit
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    put_json '/api/units/1', data_to_put
    assert_equal 400, last_response.status
  end

  # Test PUT for updating unit details with invalid id
  def test_put_update_unit_invalid_id
    data_to_put = {
      unit: { name: 'test' }
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    put_json '/api/units/12', data_to_put
    assert_equal 404, last_response.status
  end

  # Test can update unit start and end dates
  def test_put_update_unit_dates
    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    new_start = Unit.first.start_date - 1.week
    new_end = Unit.first.end_date - 1.week

    put_json '/api/units/1', { unit: { start_date: new_start } }
    assert_equal 200, last_response.status, last_response_body

    assert_equal new_start.to_i, Unit.first.start_date.to_i

    put_json '/api/units/1', { unit: { end_date: new_end } }
    assert_equal 200, last_response.status

    assert_equal new_end.to_i, Unit.first.end_date.to_i
  end

  # Test GET for getting a specific unit by invalid id
  def test_fail_units_get_by_id
    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    get '/api/units/12'
    assert_equal 404, last_response.status
  end

  def test_put_update_unit_custom_token
    unit = Unit.first
    token = 'abcdef'
    data_to_put = {
      unit: unit
    }

    # Add username and auth_token to Header
    add_auth_header_for(auth_token: token, username: 'aadmin')

    put_json '/api/units/1', data_to_put
    assert_equal 419, last_response.status
  end

  def test_put_update_unit_empty_token
    unit = Unit.first
    data_to_put = {
      unit: unit
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # Override header for empty string
    header 'auth_token', ''

    put_json '/api/units/1', data_to_put
    assert_equal 419, last_response.status
  end

  # End GET tests
  # --------------------------------------------------------------------------- #

  # --------------------------------------------------------------------------- #
  # PUT tests

  def test_update_main_convenor
    unit = FactoryBot.create :unit, with_students: false, task_count: 0, tutorials: 0, outcome_count: 0, staff_count: 0, campus_count: 0

    convenor_user = FactoryBot.create :user, :convenor
    convenor_user_role = unit.employ_staff convenor_user, Role.convenor

    data_to_put = {
      unit: {
        main_convenor_id: convenor_user_role.id
      }
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.main_convenor_user)

    put_json "/api/units/#{unit.id}", data_to_put

    unit.reload
    assert_equal 200, last_response.status
    assert_equal convenor_user_role.id, unit.main_convenor_id
  end

  def test_draft_learning_summary_upload_requirements
    unit = FactoryBot.create :unit, student_count: 1, task_count: 0
    task_def_code = FactoryBot.create(:task_definition, unit: unit, upload_requirements: [{ 'key' => 'file0', 'name' => 'Code file', 'type' => 'code' }])
    task_def_doc = FactoryBot.create(:task_definition, unit: unit, upload_requirements: [{ 'key' => 'file0', 'name' => 'Draft learning summary', 'type' => 'document' }])
    task_def_doc_code = FactoryBot.create(:task_definition, unit: unit, upload_requirements: [{ 'key' => 'file0', 'name' => 'Draft learning summary', 'type' => 'document' }, { 'key' => 'file1', 'name' => 'Code file', 'type' => 'code' }])

    # Test with a task containing non document upload requirement
    data_to_put = {
      unit: {
        draft_task_definition_id: task_def_code.id
      }
    }

    add_auth_header_for user: unit.main_convenor_user
    put_json "/api/units/#{unit.id}", data_to_put

    assert_equal 403, last_response.status
    unit.reload
    assert_nil unit.draft_task_definition_id

    # Test with task containing multiple upload requirements
    data_to_put = {
      unit: {
        draft_task_definition_id: task_def_doc_code.id
      }
    }

    add_auth_header_for user: unit.main_convenor_user
    put_json "/api/units/#{unit.id}", data_to_put

    assert_equal 403, last_response.status
    unit.reload
    assert_nil unit.draft_task_definition_id

    # Test with a singular document upload (valid draft learning summary task definition)
    data_to_put = {
      unit: {
        draft_task_definition_id: task_def_doc.id
      }
    }

    add_auth_header_for user: unit.main_convenor_user
    put_json "/api/units/#{unit.id}", data_to_put

    assert_equal 200, last_response.status
    unit.reload
    assert_equal task_def_doc.id, unit.draft_task_definition_id
  end

  def test_get_task_completion_snapshots
    unit = FactoryBot.create :unit, with_students: false, task_count: 1, stream_count: 0, tutorials: 1, campus_count: 1
    tutorial = unit.tutorials.first
    task_definition = unit.task_definitions_by_grade.first

    older_snapshot = TaskCompletionSnapshot.create!(
      unit: unit,
      snapshot_timestamp: (unit.start_date + 1.day).to_i.to_s
    )

    mid_snapshot = TaskCompletionSnapshot.create!(
      unit: unit,
      snapshot_timestamp: (unit.start_date + 8.days).to_i.to_s
    )

    latest_snapshot = TaskCompletionSnapshot.create!(
      unit: unit,
      snapshot_timestamp: (unit.start_date + 9.days).to_i.to_s
    )

    older_snapshot.store_stats!(build_task_completion_snapshot_csv(tutorial, task_definition, [TaskStatus.not_started.id]))
    mid_snapshot.store_stats!(build_task_completion_snapshot_csv(tutorial, task_definition, [TaskStatus.complete.id, TaskStatus.complete.id]))
    latest_snapshot.store_stats!(build_task_completion_snapshot_csv(tutorial, task_definition, [TaskStatus.complete.id, TaskStatus.complete.id, TaskStatus.complete.id]))
    unit.refresh_task_completion_snapshot_stats!

    add_auth_header_for(user: unit.main_convenor_user)
    header 'Host', 'localhost'
    get "/api/units/#{unit.id}/stats/task_completion_snapshots"

    assert_equal 200, last_response.status, last_response.body
    assert_equal 'gzip', last_response.headers['Content-Encoding']
    body = JSON.parse(Zlib.gunzip(last_response.body))
    assert_equal 3, body.length

    assert_equal latest_snapshot.snapshot_date.to_s, body[0]['snapshot_date'].to_date.to_s
    assert_equal mid_snapshot.snapshot_date.to_s, body[1]['snapshot_date'].to_date.to_s
    assert_equal older_snapshot.snapshot_date.to_s, body[2]['snapshot_date'].to_date.to_s

    assert_equal %w[campus_student_counts snapshot_date snapshot_timestamp status_population_stats student_count
                    submitted_task_count_student_counts target_grade_campus_student_counts target_grade_student_counts target_grade_transitions],
                 body[0].keys.sort
    expected_transitions = {
      'from_timestamp' => older_snapshot.snapshot_timestamp, 'from_week' => 1, 'to_week' => 2,
      'all' => { '0' => { '0' => 1 } }, 'campuses' => { tutorial.campus.name => { '0' => { '0' => 1 } } }
    }
    assert_equal expected_transitions, body[0]['target_grade_transitions']
    assert_not body[1].key?('target_grade_transitions')
    latest_population = body[0]['status_population_stats']['target_grades']['0'][tutorial.campus.name]
    assert_equal 3, latest_population[tutorial.abbreviation][task_definition.abbreviation]['complete']
    assert_equal 3, latest_population['__all__'][task_definition.abbreviation]['complete']
    assert_equal 3, body[0]['student_count']
    assert_equal 3, body[0]['campus_student_counts'][tutorial.campus.name]
    assert_equal 3, body[0]['target_grade_student_counts']['0']
    assert_equal 3, body[0]['target_grade_campus_student_counts']['0'][tutorial.campus.name]
    submitted_key = unit.grade_values.map { |grade| grade == task_definition.target_grade ? 1 : 0 }.join(',')
    assert_equal({ submitted_key => 3 }, body[0]['submitted_task_count_student_counts']['target_grades']['0'][tutorial.campus.name]['__all__'])
  end

  def test_get_task_completion_snapshots_queues_rebuild_when_snapshot_added
    unit = FactoryBot.create :unit, with_students: false, task_count: 1, stream_count: 0, tutorials: 1, campus_count: 1
    snapshot = TaskCompletionSnapshot.create!(unit: unit, snapshot_timestamp: 1.day.ago.to_i.to_s)
    snapshot.store_stats!(build_task_completion_snapshot_csv(unit.tutorials.first, unit.task_definitions_by_grade.first, [TaskStatus.complete.id]))
    unit.refresh_task_completion_snapshot_stats!
    TaskCompletionSnapshot.create!(unit: unit, snapshot_timestamp: Time.zone.now.to_i.to_s)

    add_auth_header_for(user: unit.main_convenor_user)
    header 'Host', 'localhost'
    get "/api/units/#{unit.id}/stats/task_completion_snapshots"

    assert_equal 202, last_response.status, last_response.body
  end

  def test_refresh_task_completion_snapshot_stats_rebuilds_outdated_file
    unit = FactoryBot.create :unit, with_students: false, task_count: 1, stream_count: 0, tutorials: 1, campus_count: 1
    old_snapshot = TaskCompletionSnapshot.create!(unit: unit, snapshot_timestamp: 1.day.ago.to_i.to_s)
    new_snapshot = TaskCompletionSnapshot.create!(unit: unit, snapshot_timestamp: Time.zone.now.to_i.to_s)
    [old_snapshot, new_snapshot].each do |snapshot|
      snapshot.store_stats!(build_task_completion_snapshot_csv(unit.tutorials.first, unit.task_definitions_by_grade.first, [TaskStatus.complete.id]))
    end
    path = FileHelper.unit_task_status_snapshot_stats_path(unit)
    Zlib::GzipWriter.open(path) { |gz| gz.write(JSON.generate([{ 'snapshot_timestamp' => old_snapshot.snapshot_timestamp, 'stats' => {} }])) }
    File.write(FileHelper.unit_task_status_snapshot_stats_meta_path(unit), JSON.generate({ 'version' => 2 }))

    entries = unit.refresh_task_completion_snapshot_stats!(new_snapshot)

    assert_equal 2, entries.length
    assert(entries.none? { |entry| entry.key?('stats') })
  end

  def test_refresh_task_completion_snapshot_stats_rebuilds_file_for_other_grade_values
    unit = FactoryBot.create :unit, with_students: false, task_count: 1, stream_count: 0, tutorials: 1, campus_count: 1
    old_snapshot = TaskCompletionSnapshot.create!(unit: unit, snapshot_timestamp: 1.day.ago.to_i.to_s)
    new_snapshot = TaskCompletionSnapshot.create!(unit: unit, snapshot_timestamp: Time.zone.now.to_i.to_s)
    [old_snapshot, new_snapshot].each do |snapshot|
      snapshot.store_stats!(build_task_completion_snapshot_csv(unit.tutorials.first, unit.task_definitions_by_grade.first, [TaskStatus.complete.id]))
    end
    path = FileHelper.unit_task_status_snapshot_stats_path(unit)
    Zlib::GzipWriter.open(path) { |gz| gz.write(JSON.generate([{ 'snapshot_timestamp' => old_snapshot.snapshot_timestamp, 'stale' => true }])) }
    meta = { 'version' => Unit::TASK_COMPLETION_SNAPSHOT_STATS_VERSION, 'grade_values' => [*unit.grade_values, 99] }
    File.write(FileHelper.unit_task_status_snapshot_stats_meta_path(unit), JSON.generate(meta))

    entries = unit.refresh_task_completion_snapshot_stats!(new_snapshot)

    assert_equal 2, entries.length
    assert(entries.none? { |entry| entry.key?('stale') })
  end

  def test_get_task_completion_snapshots_not_authorised
    unit = FactoryBot.create :unit, with_students: false, task_count: 0
    TaskCompletionSnapshot.create!(
      unit: unit,
      snapshot_timestamp: Time.zone.now.to_i.to_s
    )

    add_auth_header_for(user: User.where(role: Role.student).first)
    header 'Host', 'localhost'
    get "/api/units/#{unit.id}/stats/task_completion_snapshots"

    assert_equal 403, last_response.status
  end

  def test_get_task_completion_snapshots_queues_rebuild_when_cache_missing
    unit = FactoryBot.create :unit, with_students: false, task_count: 1, stream_count: 0, tutorials: 1, campus_count: 1
    snapshot = TaskCompletionSnapshot.create!(unit: unit, snapshot_timestamp: Time.zone.now.to_i.to_s)
    snapshot.store_stats!(build_task_completion_snapshot_csv(unit.tutorials.first, unit.task_definitions_by_grade.first, [TaskStatus.complete.id]))
    path = FileHelper.unit_task_status_snapshot_stats_path(unit, create: false)
    FileUtils.rm_f(path)

    add_auth_header_for(user: unit.main_convenor_user)
    header 'Host', 'localhost'
    get "/api/units/#{unit.id}/stats/task_completion_snapshots"

    assert_equal 202, last_response.status, last_response_body
    assert_not_nil last_response_body['id']
    assert_equal unit.id, RefreshTaskCompletionSnapshotStatsJob.jobs.last['args'].first
    assert_not File.exist?(path)
  end

  def test_post_capture_task_completion_snapshot
    Sidekiq.testing!(:inline) do
      unit = FactoryBot.create :unit

      count_before = TaskCompletionSnapshot.where(unit: unit).count

      add_auth_header_for(user: unit.main_convenor_user)
      header 'Host', 'localhost'
      post "/api/units/#{unit.id}/stats/task_completion_snapshots/capture"

      assert_equal 201, last_response.status, last_response_body
      assert_not_nil last_response_body['id']

      snapshot = TaskCompletionSnapshot.where(unit: unit).order(snapshot_timestamp: :desc).first
      assert_not_nil snapshot
      assert_equal count_before + 1, TaskCompletionSnapshot.where(unit: unit).count

      assert_equal Date.current.to_s, snapshot.snapshot_date.to_s
      assert_not_empty snapshot.load_stats
      assert File.exist?(snapshot.snapshot_file_path)
    end
  end

  def test_post_capture_task_completion_snapshot_not_authorised
    unit = FactoryBot.create :unit, with_students: false, task_count: 0

    add_auth_header_for(user: User.where(role: Role.student).first)
    header 'Host', 'localhost'
    post "/api/units/#{unit.id}/stats/task_completion_snapshots/capture"

    assert_equal 403, last_response.status
  end

  private

  def build_task_completion_snapshot_csv(tutorial, task_definition, statuses)
    headers = [
      'Student ID',
      'Username',
      'Student Name',
      'Campus',
      'Target Grade',
      'Email',
      'Portfolio',
      'Grade',
      'Rationale',
      'Assessor',
      'Tutorial',
      task_definition.abbreviation
    ]

    CSV.generate do |csv|
      csv << headers

      statuses.each_with_index do |status, index|
        csv << [
          (index + 1).to_s,
          "student-#{index + 1}",
          "Student #{index + 1}",
          tutorial.campus.abbreviation,
          tutorial.unit.grade_label(0),
          "student-#{index + 1}@example.com",
          'false',
          '',
          '',
          '',
          tutorial.abbreviation,
          status
        ]
      end
    end
  end

  def test_overflow_queue_stats_require_convenor_dashboard_or_overflow_marking_access
    unit = create(:unit, with_students: false, task_count: 0)
    other_unit = create(:unit, with_students: false, task_count: 0)
    convenor = unit.unit_roles.convenors.first
    convenor.update!(can_mark_overflow_tasks: false)
    marker = unit.employ_staff(create(:user, :tutor), Role.tutor)
    marker.update!(can_mark_overflow_tasks: true)

    [convenor.user, create(:user, :admin), marker.user].each do |user|
      add_auth_header_for(user: user)
      get "/api/units/#{unit.id}/stats/overflow_queue"
      assert_equal 200, last_response.status
      assert_equal({ 'available_to_claim_count' => 0 }, last_response_body)
    end

    get "/api/units/#{other_unit.id}/stats/overflow_queue"
    assert_equal 403, last_response.status

    marker.update!(can_mark_overflow_tasks: false)
    [marker.user, create(:user, :auditor)].each do |user|
      add_auth_header_for(user: user)
      get "/api/units/#{unit.id}/stats/overflow_queue"
      assert_equal 403, last_response.status
    end
  end

  def test_global_observer_can_read_overflow_stats_without_access_to_the_marking_queue
    unit = create(:unit, with_students: false, task_count: 0)
    observer = create(:user, :convenor, observe_all_units: true)
    add_auth_header_for(user: observer)

    get "/api/units/#{unit.id}/stats/overflow_queue"
    assert_equal 200, last_response.status
    assert_equal({ 'available_to_claim_count' => 0 }, last_response_body)

    get "/api/units/#{unit.id}/tasks/overflow"
    assert_equal 403, last_response.status

    unit.employ_staff(observer, Role.tutor)
    get "/api/units/#{unit.id}/stats/overflow_queue"
    assert_equal 403, last_response.status
  end

  def test_overflow_queue_stats_exclude_active_claims_and_include_expired_claims
    unit = create(:unit, student_count: 1, unenrolled_student_count: 0, part_enrolled_student_count: 0,
                         inactive_student_count: 0, task_count: 1,
                         feedback_warning_threshold_days: 3, feedback_overflow_threshold_days: 3)
    project = unit.active_projects.first
    task = project.task_for_task_definition(unit.task_definitions.first)
    task.update!(task_status: TaskStatus.ready_for_feedback, submission_date: 2.days.ago)
    convenor = unit.unit_roles.convenors.first
    add_auth_header_for(user: convenor.user)
    path = "/api/units/#{unit.id}/stats/overflow_queue"

    get path
    assert_equal 0, last_response_body['available_to_claim_count']
    task.update!(submission_date: 4.days.ago)
    get path
    assert_equal 1, last_response_body['available_to_claim_count']

    claim = create(:overflow_task_claim, task: task, claimed_by_unit_role: convenor)
    get path
    assert_equal 0, last_response_body['available_to_claim_count']
    claim.update!(created_at: 31.minutes.ago)
    task.add_text_comment(project.student, 'Student follow-up')
    get path
    assert_equal 1, last_response_body['available_to_claim_count']
    task.add_text_comment(convenor.user, 'Feedback in progress')
    get path
    assert_equal 0, last_response_body['available_to_claim_count']
  end

  def test_overflow_queue_stats_exclude_teaching_breaks_for_each_campus
    travel_to Time.zone.local(2026, 5, 15, 12) do
      period = create(:teaching_period, start_date: 3.weeks.ago)
      unit = create(:unit, teaching_period: period, campus_count: 2, student_count: 1, task_count: 1,
                           unenrolled_student_count: 0, part_enrolled_student_count: 0, inactive_student_count: 0,
                           feedback_warning_threshold_days: 3, feedback_overflow_threshold_days: 3)
      on_break, in_session = unit.active_projects.to_a
      period.add_break(2.days.ago, 7, [on_break.campus_id])
      definition = unit.task_definitions.first
      paused_task = on_break.task_for_task_definition(definition)
      paused_task.update!(task_status: TaskStatus.ready_for_feedback, submission_date: 4.days.ago)
      add_auth_header_for(user: unit.unit_roles.convenors.first.user)
      path = "/api/units/#{unit.id}/stats/overflow_queue"

      get path
      assert_equal 0, last_response_body['available_to_claim_count']

      other_task = in_session.task_for_task_definition(definition)
      other_task.update!(task_status: TaskStatus.ready_for_feedback, submission_date: 4.days.ago)
      get path
      assert_equal 1, last_response_body['available_to_claim_count']

      # Exactly three days had elapsed before the campus break started.
      paused_task.update!(submission_date: 5.days.ago)
      get path
      assert_equal 2, last_response_body['available_to_claim_count']
    end
  end
end
