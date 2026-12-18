# frozen_string_literal: true

require 'test_helper'

class TiiActionApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::TiiTestHelper
  include TestHelpers::TestFileHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  setup do
    TiiAction.delete_all
    setup_tii_features_enabled
    setup_tii_eula

    # Create a task definition with two attachments
    @unit = FactoryBot.create(:unit, with_students: false, task_count: 0)

    @task_def = FactoryBot.create(
      :task_definition,
      unit: @unit,
      upload_requirements:
        [
          {
            'key' => 'file0',
            'name' => 'My document',
            'type' => 'document',
            'tii_check' => true,
            'tii_pct' => 10
          }
        ]
    )

    ga1 = TiiGroupAttachment.create(
      task_definition: @task_def,
      status: :complete,
      filename: 'test.doc',
      file_sha1_digest: 'digest'
    )
    ga2 = TiiGroupAttachment.create(
      task_definition: @task_def,
      status: :complete,
      filename: 'test1.doc',
      file_sha1_digest: 'digest'
    )

    TiiActionUploadTaskResources.find_or_create_by(entity: ga1)
    TiiActionUploadTaskResources.find_or_create_by(entity: ga2)

    # Accept the eula
    @convenor = @unit.main_convenor_user
    @convenor.accept_tii_eula

    @student = FactoryBot.create(:user, :student)

    @tutor = FactoryBot.create(:user, :tutor)

    @project = @unit.enrol_student(@student, Campus.first)

    @unit.employ_staff(@tutor, Role.tutor)

    @task = @project.task_for_task_definition(@task_def)

    # Create a submission
    sub1 = TiiSubmission.create(
      task: @task,
      idx: 0,
      filename: 'test.doc',
      status: :created,
      submitted_by_user: @convenor
    )

    sub2 = TiiSubmission.create(
      task: @task,
      idx: 1,
      filename: 'test1.doc',
      status: :created,
      submitted_by_user: @convenor
    )

    TiiActionUploadSubmission.find_or_create_by(entity: sub1).update(retry: false)
    TiiActionUploadSubmission.find_or_create_by(entity: sub2).update(retry: false)
  end

  teardown do
    @unit.destroy!
  end

  def test_get_unit_tii_actions
    add_auth_header_for(user: @convenor)
    get "/api/tii_actions?unit_id=#{@unit.id}"

    assert_equal 200, last_response.status
    assert_equal 4, last_response_body.length, last_response_body

    assert_equal 2, last_response_body.select { |a| a['type'] == 'TiiActionUploadTaskResources' }.length
    assert_equal 2, last_response_body.select { |a| a['type'] == 'TiiActionUploadSubmission' }.length
  end

  def test_get_a_page_of_actions
    add_auth_header_for(user: @convenor)
    get "/api/tii_actions?unit_id=#{@unit.id}&limit=2"

    assert_equal 200, last_response.status
    assert_equal 2, last_response_body.length, last_response_body
    assert_equal 2, last_response_body.select { |a| a['type'] == 'TiiActionUploadSubmission' }.length

    get "/api/tii_actions?unit_id=#{@unit.id}&limit=2&offset=2"
    assert_equal 2, last_response_body.length, last_response_body

    assert_equal 2, last_response_body.select { |a| a['type'] == 'TiiActionUploadTaskResources' }.length
  end

  def test_get_actions_with_page_metadata
    add_auth_header_for(user: @convenor)
    get "/api/tii_actions?unit_id=#{@unit.id}&page=1&per_page=2"

    assert_equal 200, last_response.status
    assert_equal 4, last_response_body['total']
    assert_equal 1, last_response_body['page']
    assert_equal 2, last_response_body['per_page']
    assert_equal 2, last_response_body['items'].length
    first_page_ids = last_response_body['items'].pluck('id')

    get "/api/tii_actions?unit_id=#{@unit.id}&page=2&per_page=2"

    assert_equal 200, last_response.status
    assert_equal 4, last_response_body['total']
    assert_equal 2, last_response_body['items'].length
    assert_empty first_page_ids & last_response_body['items'].pluck('id')

    get "/api/tii_actions?unit_id=#{@unit.id}&page=1&query=TiiActionUploadSubmission"

    assert_equal 2, last_response_body['total']
    assert_equal 2, last_response_body['items'].length
  end

  def test_get_paged_actions_sorts_by_type_then_id
    add_auth_header_for(user: @convenor)
    expected = @unit.tii_actions.where(complete: false).sort_by { |action| [action.type, action.id] }

    get '/api/tii_actions', unit_id: @unit.id, page: 1, sort: 'type', direction: 'asc'

    assert_equal 200, last_response.status
    assert_equal expected.map(&:id), last_response_body['items'].pluck('id')
  end

  def test_get_paged_actions_rejects_invalid_sort_parameters
    add_auth_header_for(user: @convenor)

    get '/api/tii_actions', unit_id: @unit.id, page: 1, sort: 'type desc'
    assert_equal 400, last_response.status

    get '/api/tii_actions', unit_id: @unit.id, page: 1, direction: 'asc, id'
    assert_equal 400, last_response.status
  end

  def test_search_actions_by_displayed_resource_description
    add_auth_header_for(user: @convenor)

    get "/api/tii_actions?unit_id=#{@unit.id}&page=1&query=assessment%20resources"

    assert_equal 200, last_response.status
    assert_equal 2, last_response_body['total']
    assert(last_response_body['items'].all? { |item| item['description'].include?('assessment resources') })

    get "/api/tii_actions?unit_id=#{@unit.id}&page=1&query=test.doc"

    assert_equal 200, last_response.status
    assert_equal 2, last_response_body['total']
    assert_equal %w[TiiActionUploadSubmission TiiActionUploadTaskResources],
                 last_response_body['items'].pluck('type').sort
  end

  def test_search_actions_by_displayed_user_name_and_action_type
    @convenor.update!(first_name: 'Eliya', last_name: 'Geerlings')
    add_auth_header_for(user: User.where(role: Role.admin).first)

    get '/api/tii_actions?page=1&query=Eliya'

    assert_equal 200, last_response.status
    assert_equal 1, last_response_body['total']
    assert_equal 'TiiActionAcceptEula', last_response_body.dig('items', 0, 'type')
    assert_includes last_response_body.dig('items', 0, 'description'), 'Eliya Geerlings'

    get '/api/tii_actions?page=1&query=Eliya%20Geerlings'

    assert_equal 1, last_response_body['total']

    get "/api/tii_actions?unit_id=#{@unit.id}&page=1&query=Eliya"

    assert_equal 200, last_response.status
    assert_equal 0, last_response_body['total']

    get '/api/tii_actions?page=1&show_complete=true&query=Fetch%20Tii%20EULA'

    assert_equal 200, last_response.status
    assert_equal 1, last_response_body['total']
    assert_equal 'TiiActionFetchEula', last_response_body.dig('items', 0, 'type')
  end

  def test_search_actions_by_submission_student_and_displayed_error
    @student.update!(username: 'visible_student')
    action = TiiActionUploadSubmission.first
    action.update!(error_code: :excessive_retries)
    add_auth_header_for(user: @convenor)

    get "/api/tii_actions?unit_id=#{@unit.id}&page=1&query=visible_student"

    assert_equal 200, last_response.status
    assert_equal 2, last_response_body['total']
    assert(last_response_body['items'].all? { |item| item['description'].include?('visible_student') })

    get "/api/tii_actions?unit_id=#{@unit.id}&page=1&query=excessive%20retries"

    assert_equal 200, last_response.status
    assert_equal [action.id], last_response_body['items'].pluck('id')
    assert_equal 'Failed due to excessive retries', last_response_body.dig('items', 0, 'error_message')
  end

  def test_get_all_tii_actions
    add_auth_header_for(user: User.where(role: Role.admin).first)
    get "/api/tii_actions"

    assert_equal 200, last_response.status
    assert_equal 5, last_response_body.length, last_response_body

    assert_equal 2, last_response_body.select { |a| a['type'] == 'TiiActionUploadTaskResources' }.length
    assert_equal 2, last_response_body.select { |a| a['type'] == 'TiiActionUploadSubmission' }.length
    assert_equal 1, last_response_body.select { |a| a['type'] == 'TiiActionAcceptEula' }.length
  end

  def test_ensure_access_to_get_actions
    add_auth_header_for(user: @convenor)
    get "/api/tii_actions"

    assert_equal 403, last_response.status

    add_auth_header_for(user: @tutor)
    get "/api/tii_actions"

    assert_equal 403, last_response.status

    add_auth_header_for(user: @student)
    get "/api/tii_actions"

    assert_equal 403, last_response.status

    add_auth_header_for(user: @tutor)
    get "/api/tii_actions?unit_id=#{@unit.id}"

    assert_equal 403, last_response.status

    add_auth_header_for(user: @student)
    get "/api/tii_actions?unit_id=#{@unit.id}"

    assert_equal 403, last_response.status
  end

  def test_trigger_action_via_put
    TiiActionJob.clear
    add_auth_header_for(user: User.where(role: Role.admin).first)
    action = TiiActionUploadSubmission.last
    put_json "/api/tii_actions/#{action.id}", { action: 'retry' }

    assert_equal 200, last_response.status
    assert_equal 1, TiiActionJob.jobs.size
    assert_equal action.id, TiiActionJob.jobs.first['args'].first
    TiiActionJob.clear
  end

  def test_trigger_action_via_put_multiple
    TiiActionJob.clear
    add_auth_header_for(user: User.where(role: Role.admin).first)
    action = TiiActionUploadSubmission.last
    # Ensure retry is false
    action.update(retry: false)

    assert_not action.retry

    put_json "/api/tii_actions/#{action.id}", { action: 'retry' }
    assert_equal 200, last_response.status

    # Ensure 2nd put does not cause action to be scheduled twice
    put_json "/api/tii_actions/#{action.id}", { action: 'retry' }
    assert_equal 403, last_response.status

    assert_equal 1, TiiActionJob.jobs.size
    assert_equal action.id, TiiActionJob.jobs.first['args'].first
    TiiActionJob.clear
  end
end
