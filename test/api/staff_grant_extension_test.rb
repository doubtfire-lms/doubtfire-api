require 'test_helper'

class StaffGrantExtensionTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def test_staff_grant_extension_success
    unit = FactoryBot.create(:unit)
    project = unit.projects.first
    student = FactoryBot.create(:user, role: Role.student)
    student = FactoryBot.create(:user, role: Role.student) if student.id == project.id
    project.update!(user: student)
    assert_not_equal project.id, project.student.id
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)

    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Staff Grant Extension Test',
                              description: 'Test task for staff grant extension',
                              weighting: 4,
                              target_grade: 0,
                              start_date: Time.zone.now - 1.week,
                              target_date: Time.zone.now + 1.week,
                              due_date: Time.zone.now + 2.weeks,
                              abbreviation: 'STAFFGRANTTEST',
                              restrict_status_updates: false,
                              upload_requirements: [],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!
    data_to_post = {
      project_ids: [project.id],
      task_definition_id: td.id,
      weeks_requested: 1,
      comment: 'Staff granted extension'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 201, last_response.status

    response = last_response_body
    assert_equal 1, response['success'].length, 'Should have one successful extension'
    assert_empty response['errors'], 'Should have no errors'
    assert_empty response['ignored'], 'Should have no ignored rows'
    row = response['success'][0]['row']
    assert_equal project.id, row['project_id']
    assert_equal student.username, row['username']
    assert_match(/\A1 week: /, response['success'][0]['message'])
    assert_equal 1, project.task_for_task_definition(td).extensions

    td.destroy!
    unit.destroy!
  end

  def test_staff_grant_extension_unauthorized
    unit = FactoryBot.create(:unit)
    project = unit.projects.first
    student = project.student # Using student instead of staff
    td = unit.task_definitions.first

    data_to_post = {
      project_ids: [project.id],
      task_definition_id: td.id,
      weeks_requested: 1,
      comment: 'Unauthorized attempt'
    }

    add_auth_header_for user: student
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 403, last_response.status, 'Should not allow non-staff to grant extensions'
  end

  def test_staff_grant_extension_invalid_weeks
    unit = FactoryBot.create(:unit)
    project = unit.projects.first
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)
    td = unit.task_definitions.first

    data_to_post = {
      project_ids: [project.id],
      task_definition_id: td.id,
      weeks_requested: 0,
      comment: 'Invalid weeks'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 403, last_response.status, 'Should not allow 0 weeks extension'
  end

  def test_staff_grant_extension_negative_weeks
    unit = FactoryBot.create(:unit)
    project = unit.projects.first
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)
    td = unit.task_definitions.first

    data_to_post = {
      project_ids: [project.id],
      task_definition_id: td.id,
      weeks_requested: -1,
      comment: 'Negative weeks'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 403, last_response.status, 'Should not allow negative weeks extension'
  end

  def test_staff_grant_extension_missing_params
    unit = FactoryBot.create(:unit)
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)

    data_to_post = {
      project_ids: [1],
      # Missing task_definition_id and weeks_requested
      comment: 'Missing params'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 400, last_response.status, 'Should require all parameters'
  end

  def test_staff_grant_extension_reports_each_project
    unit = FactoryBot.create(:unit)
    project = unit.projects.first
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)
    td = unit.task_definitions.first
    td.update!(target_date: Time.zone.now + 1.week, due_date: Time.zone.now + 2.weeks)

    at_deadline = unit.projects.create!(user: FactoryBot.create(:user, role: Role.student), enrolled: true)
    at_deadline.task_for_task_definition(td).update!(extensions: 1)
    withdrawn = unit.projects.create!(user: FactoryBot.create(:user, role: Role.student), enrolled: false)
    other_unit_project = FactoryBot.create(:unit).projects.first

    data_to_post = {
      project_ids: [project.id, at_deadline.id, withdrawn.id, other_unit_project.id, 999_999, project.id],
      task_definition_id: td.id,
      weeks_requested: 1,
      comment: 'Per project results'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 201, last_response.status

    response = last_response_body
    ids = ->(key) { response[key].map { |r| r['row']['project_id'] } }
    assert_equal [project.id], ids.call('success'), 'Duplicate IDs should be granted once'
    assert_equal [withdrawn.id], ids.call('ignored')
    assert_equal 'Student is no longer enrolled', response['ignored'][0]['message']
    assert_equal [at_deadline.id, other_unit_project.id, 999_999], ids.call('errors')
    assert_equal 'Project not found in this unit', response['errors'][1]['message']

    # A failed row does not undo the others, and leaves nothing behind
    assert_equal 1, project.task_for_task_definition(td).extensions
    at_deadline_task = at_deadline.task_for_task_definition(td)
    assert_equal 1, at_deadline_task.reload.extensions
    assert_empty ExtensionComment.where(task_id: at_deadline_task.id)
    assert_equal 0, withdrawn.task_for_task_definition(td).extensions
  end

  def test_staff_grant_extension_flexible_dates
    unit = FactoryBot.create(:unit)
    unit.update!(allow_flexible_dates: true)
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)

    data_to_post = {
      project_ids: [unit.projects.first.id],
      task_definition_id: unit.task_definitions.first.id,
      weeks_requested: 1,
      comment: 'Flexible dates'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 403, last_response.status
  end

  def test_staff_grant_extension_other_unit_staff
    unit = FactoryBot.create(:unit)
    staff = FactoryBot.create(:user, role: Role.tutor)
    FactoryBot.create(:unit).employ_staff(staff, Role.tutor)

    data_to_post = {
      project_ids: [],
      task_definition_id: unit.task_definitions.first.id,
      weeks_requested: 1,
      comment: 'Wrong unit'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 403, last_response.status
  end

  def test_staff_grant_extension_invalid_unit
    unit = FactoryBot.create(:unit)
    project = unit.projects.first
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)
    td = unit.task_definitions.first

    data_to_post = {
      project_ids: [project.id],
      task_definition_id: td.id,
      weeks_requested: 1,
      comment: 'Invalid unit'
    }

    add_auth_header_for user: staff
    post_json "/api/units/999999/staff-grant-extension", data_to_post
    assert_equal 404, last_response.status, 'Should return 404 for invalid unit'
  end

  def test_staff_grant_extension_invalid_task
    unit = FactoryBot.create(:unit)
    project = unit.projects.first
    staff = FactoryBot.create(:user, role: Role.tutor)
    unit.employ_staff(staff, Role.tutor)

    data_to_post = {
      project_ids: [project.id],
      task_definition_id: 999_999,
      weeks_requested: 1,
      comment: 'Invalid task'
    }

    add_auth_header_for user: staff
    post_json "/api/units/#{unit.id}/staff-grant-extension", data_to_post
    assert_equal 404, last_response.status, 'Should return 404 for invalid task definition'
  end
end
