require 'test_helper'

class LmsIntegrationApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  setup do
    @original_lti_enabled = Doubtfire::Application.config.lti_enabled
    @original_lti_internal_url = Doubtfire::Application.config.lti_internal_url
    @original_lti_internal_key = Doubtfire::Application.config.lti_internal_key
    Doubtfire::Application.config.lti_enabled = true
    Doubtfire::Application.config.lti_internal_url = 'http://lti.test'
    Doubtfire::Application.config.lti_internal_key = 'internal-test-key'
  end

  teardown do
    Doubtfire::Application.config.lti_enabled = @original_lti_enabled
    Doubtfire::Application.config.lti_internal_url = @original_lti_internal_url
    Doubtfire::Application.config.lti_internal_key = @original_lti_internal_key
  end

  def test_admin_can_manage_lms_for_unit_without_staff_role
    unit = FactoryBot.create(:unit, with_students: false)
    admin = FactoryBot.create(:user, :admin)
    add_auth_header_for(user: admin)
    stub_link(unit)

    get "/api/units/#{unit.id}/lms"

    assert_equal 200, last_response.status, last_response.inspect
    assert_equal true, last_response_body['can_manage']

    patch "/api/units/#{unit.id}/lms/settings", { auto_sync_students: true }
    assert_equal 200, last_response.status, last_response.inspect
  end

  def test_main_convenor_can_manage_lms
    unit = FactoryBot.create(:unit, with_students: false)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit)

    get "/api/units/#{unit.id}/lms"

    assert_equal 200, last_response.status, last_response.inspect
    assert_equal true, last_response_body['can_manage']
  end

  def test_other_unit_convenor_can_read_saved_settings_course_data_and_grade_item
    unit = FactoryBot.create(:unit, with_students: false)
    unit.create_lms_integration!(auto_sync_students: true)
    sign_in_other_convenor(unit)
    stub_link(unit, course_data_available: true)
    stub_request(:post, internal_url(unit, 'course-data')).to_return(
      status: 200, body: { groups: [{ id: 7, name: 'Lab 1' }] }.to_json, headers: { 'Content-Type' => 'application/json' }
    )
    stub_request(:get, internal_url(unit, 'grade-line-item')).to_return(
      status: 200, body: grade_line_item_status(configured: true).to_json, headers: { 'Content-Type' => 'application/json' }
    )

    get "/api/units/#{unit.id}/lms"
    assert_equal 200, last_response.status, last_response.inspect
    assert_equal false, last_response_body['can_manage']
    assert_equal 'course-1', last_response_body.dig('link', 'contextId')
    assert last_response_body.dig('integration', 'auto_sync_students')

    get "/api/units/#{unit.id}/lms/course_data"
    assert_equal 200, last_response.status, last_response.inspect
    assert_equal 'Lab 1', last_response_body.dig('groups', 0, 'name')

    get "/api/units/#{unit.id}/lms/grade_line_item"
    assert_equal 200, last_response.status, last_response.inspect
    assert last_response_body['configured']
  end

  def test_other_unit_convenor_cannot_change_settings_or_run_lms_actions
    unit = FactoryBot.create(:unit, with_students: false)
    integration = unit.create_lms_integration!(auto_sync_students: true)
    sign_in_other_convenor(unit)
    path = "/api/units/#{unit.id}/lms"

    patch "#{path}/settings", { auto_sync_students: false }
    assert_equal 403, last_response.status, last_response.inspect
    put path, { auto_sync_students: false }
    assert_equal 403, last_response.status, last_response.inspect
    delete "#{path}/link"
    assert_equal 403, last_response.status, last_response.inspect
    post "#{path}/prefill_group_mappings", { groups: [{ id: 7, name: 'Lab 1' }] }
    assert_equal 403, last_response.status, last_response.inspect
    %w[validate grade_line_item].each do |action|
      post "#{path}/#{action}"
      assert_equal 403, last_response.status, action
    end
    %w[import_students import_extensions sync_grades].each do |action|
      [true, false].each do |preview|
        post "#{path}/#{action}", { preview_only: preview }
        assert_equal 403, last_response.status, action
      end
    end

    assert integration.reload.auto_sync_students?
    assert_empty ImportLmsStudentsJob.jobs
    assert_empty ImportLmsExtensionsJob.jobs
    assert_empty SyncLmsGradesJob.jobs
  end

  def test_tutoring_the_unit_does_not_grant_lms_access
    unit = FactoryBot.create(:unit, with_students: false)
    tutor = FactoryBot.create(:user, :convenor)
    unit.employ_staff(tutor, Role.tutor)
    add_auth_header_for(user: tutor)

    get "/api/units/#{unit.id}/lms"
    assert_equal 403, last_response.status, last_response.inspect
  end

  def test_system_convenor_without_a_role_in_the_unit_cannot_manage_lms
    unit = FactoryBot.create(:unit, with_students: false)
    add_auth_header_for(user: FactoryBot.create(:user, :convenor))

    get "/api/units/#{unit.id}/lms"
    assert_equal 403, last_response.status, last_response.inspect
  end

  def test_observer_only_convenor_cannot_manage_lms
    unit = FactoryBot.create(:unit, with_students: false)
    observer = FactoryBot.create(:user, :convenor)
    unit.employ_staff(observer, Role.convenor).update!(observer_only: true)
    add_auth_header_for(user: observer)

    get "/api/units/#{unit.id}/lms"
    assert_equal 403, last_response.status, last_response.inspect

    patch "/api/units/#{unit.id}/lms/settings", { auto_sync_students: true }
    assert_equal 403, last_response.status, last_response.inspect

    post "/api/units/#{unit.id}/lms/import_students", { preview_only: true }
    assert_equal 403, last_response.status, last_response.inspect
    assert_empty ImportLmsStudentsJob.jobs
  end

  def test_convenor_can_retry_grade_line_item_setup
    unit = FactoryBot.create(:unit, with_students: false)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit)
    retry_request = stub_request(:post, internal_url(unit, 'grade-line-item'))
                    .with(headers: { 'X-Internal-Key' => 'internal-test-key' })
                    .to_return(
                      status: 200,
                      body: grade_line_item_status(configured: true).to_json,
                      headers: { 'Content-Type' => 'application/json' }
                    )

    post "/api/units/#{unit.id}/lms/grade_line_item"

    assert_equal 201, last_response.status, last_response.inspect
    assert last_response_body['configured']
    assert_requested retry_request
  end

  def test_student_cannot_retry_grade_line_item_setup
    unit = FactoryBot.create(:unit, with_students: false)
    add_auth_header_for(user: FactoryBot.create(:user, :student))

    post "/api/units/#{unit.id}/lms/grade_line_item"

    assert_equal 403, last_response.status, last_response.inspect
  end

  def test_retry_grade_line_item_propagates_lti_error
    unit = FactoryBot.create(:unit, with_students: false)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit)
    stub_request(:post, internal_url(unit, 'grade-line-item')).to_return(
      status: 422,
      body: { error: 'Enable Assignment and Grade Services, relaunch OnTrack and retry.' }.to_json,
      headers: { 'Content-Type' => 'application/json' }
    )

    post "/api/units/#{unit.id}/lms/grade_line_item"

    assert_equal 422, last_response.status, last_response.inspect
    assert_equal 'Enable Assignment and Grade Services, relaunch OnTrack and retry.',
                 last_response_body['error']
  end

  def test_grade_sync_is_not_queued_without_a_configured_line_item
    unit = FactoryBot.create(:unit, with_students: false)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit)
    stub_request(:get, internal_url(unit, 'grade-line-item')).to_return(
      status: 200,
      body: grade_line_item_status(configured: false).to_json,
      headers: { 'Content-Type' => 'application/json' }
    )

    post "/api/units/#{unit.id}/lms/sync_grades"

    assert_equal 422, last_response.status, last_response.inspect
    assert_equal 'Grade sync is not configured for this LMS course.', last_response_body['error']
    assert_empty SyncLmsGradesJob.jobs
  end

  def test_settings_patch_only_changes_the_given_toggles
    unit = FactoryBot.create(:unit, with_students: false)
    integration = unit.create_lms_integration!(group_mapping_enabled: true, validated: true, validated_at: Time.zone.now)
    integration.lms_group_mappings.create!(lms_group_id: 7, lms_group_name: 'Lab 1', target_type: 'ignore')
    add_auth_header_for(user: unit.main_convenor_user)

    patch "/api/units/#{unit.id}/lms/settings", { auto_sync_students: true }

    assert_equal 200, last_response.status, last_response.inspect
    integration.reload
    assert integration.auto_sync_students?
    assert integration.group_mapping_enabled?
    assert integration.validated?
    assert_equal 1, integration.lms_group_mappings.count
  end

  def test_grade_rationale_setting_is_read_only_when_disabled_for_the_deployment
    config = Doubtfire::Application.config
    original = config.lti_grade_rationale_enabled
    config.lti_grade_rationale_enabled = false
    unit = FactoryBot.create(:unit, with_students: false)
    integration = unit.create_lms_integration!(send_grade_rationale: true)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit)
    path = "/api/units/#{unit.id}/lms"

    get path
    assert_equal 200, last_response.status, last_response.inspect
    assert_equal false, last_response_body['grade_rationale_enabled']

    patch "#{path}/settings", { send_grade_rationale: false }
    assert_equal 403, last_response.status, last_response.inspect
    assert integration.reload.send_grade_rationale?

    patch "#{path}/settings", { skip_ungraded: false }
    assert_equal 200, last_response.status, last_response.inspect
    assert_not integration.reload.skip_ungraded?
  ensure
    config.lti_grade_rationale_enabled = original
  end

  def test_settings_patch_keeps_validation_when_extensions_turn_off
    unit = FactoryBot.create(:unit, with_students: false)
    integration = unit.create_lms_integration!(fetch_extensions: true, auto_sync_extensions: true, validated: true, validated_at: Time.zone.now)
    add_auth_header_for(user: unit.main_convenor_user)

    patch "/api/units/#{unit.id}/lms/settings", { fetch_extensions: false }

    assert_equal 200, last_response.status, last_response.inspect
    integration.reload
    assert_not integration.fetch_extensions?
    assert_not integration.auto_sync_extensions?
    assert integration.validated?
  end

  def test_settings_patch_invalidates_when_extensions_turn_on
    unit = FactoryBot.create(:unit, with_students: false)
    integration = unit.create_lms_integration!(validated: true, validated_at: Time.zone.now)
    add_auth_header_for(user: unit.main_convenor_user)

    patch "/api/units/#{unit.id}/lms/settings", { fetch_extensions: true }

    assert_equal 200, last_response.status, last_response.inspect
    assert_not integration.reload.validated?
  end

  def test_settings_patch_saves_the_assignment_and_invalidates
    unit = FactoryBot.create(:unit, with_students: false)
    integration = unit.create_lms_integration!(fetch_extensions: true, assignment_id: 1, assignment_name: 'Old', validated: true, validated_at: Time.zone.now)
    add_auth_header_for(user: unit.main_convenor_user)

    patch "/api/units/#{unit.id}/lms/settings", { assignment_id: 2, assignment_name: 'Portfolio' }

    assert_equal 200, last_response.status, last_response.inspect
    integration.reload
    assert_equal 2, integration.assignment_id
    assert_equal 'Portfolio', integration.assignment_name
    assert_not integration.validated?
  end

  def test_student_cannot_patch_settings
    unit = FactoryBot.create(:unit)
    add_auth_header_for(user: unit.active_projects.first.student)

    patch "/api/units/#{unit.id}/lms/settings", { auto_sync_students: true }

    assert_equal 403, last_response.status, last_response.inspect
  end

  def test_grade_sync_preview_is_queued_without_a_configured_line_item
    unit = FactoryBot.create(:unit, with_students: false)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit)

    post "/api/units/#{unit.id}/lms/sync_grades", { preview_only: true }

    assert_equal 201, last_response.status, last_response.inspect
    assert_equal([[unit.id, true]], SyncLmsGradesJob.jobs.map { |job| job['args'] })
  ensure
    SyncLmsGradesJob.clear
  end

  def test_student_import_needs_validated_mappings_when_the_plugin_is_available
    unit = FactoryBot.create(:unit, with_students: false)
    unit.create_lms_integration!(group_mapping_enabled: true)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit, course_data_available: true)

    post "/api/units/#{unit.id}/lms/import_students", { preview_only: true }

    assert_equal 422, last_response.status, last_response.inspect
    assert_empty ImportLmsStudentsJob.jobs
  end

  def test_student_import_ignores_unvalidated_mappings_without_the_plugin
    unit = FactoryBot.create(:unit, with_students: false)
    unit.create_lms_integration!(group_mapping_enabled: true)
    add_auth_header_for(user: unit.main_convenor_user)
    stub_link(unit, course_data_available: false)

    post "/api/units/#{unit.id}/lms/import_students", { preview_only: true }

    assert_equal 201, last_response.status, last_response.inspect
    assert_equal 1, ImportLmsStudentsJob.jobs.length
  ensure
    ImportLmsStudentsJob.clear
  end

  private

  def sign_in_other_convenor(unit)
    other_convenor = FactoryBot.create(:user, :convenor)
    unit.employ_staff(other_convenor, Role.convenor)
    add_auth_header_for(user: other_convenor)
  end

  def internal_url(unit, path)
    "http://lti.test/lti/api/internal/units/#{unit.id}/#{path}"
  end

  def stub_link(unit, course_data_available: false)
    stub_request(:get, internal_url(unit, 'link')).to_return(
      status: 200,
      body: { linked: true, contextId: 'course-1', courseDataAvailable: course_data_available }.to_json,
      headers: { 'Content-Type' => 'application/json' }
    )
  end

  def grade_line_item_status(configured:)
    return { configured: false, visibility: 'unknown' } unless configured

    {
      configured: true,
      visibility: 'unknown',
      lineItem: { id: 'https://moodle.test/lineitem/1', label: 'OnTrack', scoreMaximum: 100 }
    }
  end
end
