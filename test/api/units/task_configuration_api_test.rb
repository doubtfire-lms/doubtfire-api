require 'test_helper'

class TaskConfigurationApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def setup
    @unit = FactoryBot.create(:unit, with_students: false, task_count: 0, assessment_enabled: true)
    @image = FactoryBot.create(:overseer_image)
    @step = { name: 'Check formatting', display_name: 'Formatting', step_type: 'status_check', run_command: 'check-format' }
  end

  def test_enrolled_administrator_sees_task_configuration_and_keeps_student_role
    sign_in_as_enrolled(:admin)
    create_task_with_step

    get "/api/units/#{@unit.id}"

    assert_equal 200, last_response.status, last_response_body
    assert_equal 'Student', last_response_body['my_role']
    definition = last_response_body.fetch('task_definitions').sole
    assert definition.key?('restrict_status_updates')
    assert_overseer_configuration definition
  end

  def test_student_only_sees_public_step_details
    sign_in_as_enrolled(:student)
    create_task_with_step

    get "/api/units/#{@unit.id}?include_task_config=true"

    assert_equal 200, last_response.status, last_response_body
    definition = last_response_body.fetch('task_definitions').sole
    assert_not definition.key?('restrict_status_updates')
    assert_not definition.key?('overseer_image_id')
    assert_not definition.key?('overseer_resource_files')
    public_step = definition.fetch('overseer_steps').sole
    assert_equal @step[:display_name], public_step['display_name']
    assert_json_limit_keys_to_exactly %w[id task_definition_id display_name display_description step_type enabled], public_step
  end

  def test_enrolled_administrator_keeps_configuration_after_saving_steps_and_task_definition
    sign_in_as_enrolled(:admin)
    definition = FactoryBot.create(:task_definition, unit: @unit, overseer_image: @image)
    task_url = "/api/units/#{@unit.id}/task_definitions/#{definition.id}"

    Doubtfire::Application.config.stub(:overseer_enabled, true) do
      post_json "#{task_url}/overseer_steps", { overseer_step: @step }
      assert_equal 201, last_response.status, last_response_body
      assert_equal @step[:run_command], last_response_body['run_command']

      put_json "#{task_url}/overseer_steps/#{last_response_body.fetch('id')}", { overseer_step: { timeout: 45 } }
      assert_equal 200, last_response.status, last_response_body
      assert_equal 45, last_response_body['timeout']
      assert_equal @step[:run_command], last_response_body['run_command']
    end

    put_json task_url, { task_def: { name: 'Formatting lab' } }
    assert_equal 200, last_response.status, last_response_body
    assert_overseer_configuration last_response_body
  end

  def test_enrolled_administrator_sees_inherited_steps_when_importing_module_tasks
    sign_in_as_enrolled(:admin)
    source = Unit.create!(name: 'Formatting basics', code: 'FMT', description: 'Code layout', learning_module: true, active: false)
    definition = source.task_definitions.create!(name: 'Formatting lab', abbreviation: 'FMT1',
                                                 upload_requirements: [], overseer_image: @image)
    definition.overseer_steps.create!(@step)

    post_json "/api/units/#{@unit.id}/module_task_definitions", { task_definition_ids: [definition.id] }

    assert_equal 201, last_response.status, last_response_body
    assert_overseer_configuration last_response_body.sole
  end

  private

  def sign_in_as_enrolled(role)
    user = FactoryBot.create(:user, role)
    @unit.enrol_student(user, Campus.first)
    add_auth_header_for(user: user)
  end

  def create_task_with_step
    definition = FactoryBot.create(:task_definition, unit: @unit, overseer_image: @image)
    definition.overseer_steps.create!(@step)
  end

  def assert_overseer_configuration(definition)
    assert_equal @image.id, definition['overseer_image_id']
    assert definition.key?('overseer_resource_files')
    step = definition.fetch('overseer_steps').sole
    assert_equal @step[:name], step['name']
    assert_equal @step[:run_command], step['run_command']
    assert_equal 0, step['sort_order']
  end
end
