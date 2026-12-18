require 'test_helper'

class LearningOutcomeContextApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper
  include TestHelpers::TestFileHelper

  def app
    Rails.application
  end

  def test_all_outcome_routes_reject_unsupported_contexts
    user = FactoryBot.create(:user, :admin)
    add_auth_header_for user: user
    path = "/api/users/#{user.id}/outcomes"

    get "#{path}/csv"
    assert_equal 400, last_response.status

    post "#{path}/csv", file: upload_file_csv('test_files/COS10001-UnitAndTaskLearningOutcomes.csv')
    assert_equal 400, last_response.status

    post_json path, abbreviation: 'LO1', short_description: 'Explain recursion'
    assert_equal 400, last_response.status

    put_json "#{path}/1", short_description: 'Changed'
    assert_equal 400, last_response.status

    delete "#{path}/1"
    assert_equal 400, last_response.status
  end

  def test_all_contextual_feedback_chip_routes_reject_unsupported_contexts
    user = FactoryBot.create(:user, :admin)
    add_auth_header_for user: user
    path = "/api/users/#{user.id}"

    get "#{path}/feedback_chips"
    assert_equal 400, last_response.status

    ["#{path}/feedback_chips/csv", "#{path}/outcomes/1/feedback_chips/csv"].each do |url|
      get url
      assert_equal 400, last_response.status, url

      post url, file: upload_file_csv('test_files/feedback/unit_feedback_chip.csv')
      assert_equal 400, last_response.status, url
    end
  end

  def test_malformed_context_id_is_rejected_before_lookup
    unit = FactoryBot.create(:unit, with_students: false, task_count: 0, outcome_count: 1)
    add_auth_header_for user: unit.main_convenor_user
    path = "/api/units/#{unit.id}invalid/outcomes"

    assert_no_difference 'LearningOutcome.count' do
      post_json path, abbreviation: 'LO1', short_description: 'Explain recursion'
      assert_equal 404, last_response.status
    end

    get "#{path}/#{unit.learning_outcomes.first.id}/feedback_chips/csv"
    assert_equal 404, last_response.status
  end

  def test_feedback_chip_csv_requires_an_outcome_in_the_requested_context
    unit, other_unit = FactoryBot.create_list(:unit, 2, with_students: false, task_count: 0, outcome_count: 1)
    task = FactoryBot.create(:task_definition, unit: unit, outcome_count: 1)
    global = FactoryBot.create(:learning_outcome, context_id: nil, context_type: nil)
    add_auth_header_for user: unit.main_convenor_user

    unit_path = "/api/units/#{unit.id}/outcomes"
    task_path = "/api/task_definitions/#{task.id}/outcomes"
    mismatches = [
      "#{unit_path}/#{other_unit.learning_outcomes.first.id}",
      "#{unit_path}/#{task.learning_outcomes.first.id}",
      "#{unit_path}/#{global.id}",
      "#{task_path}/#{unit.learning_outcomes.first.id}"
    ]

    mismatches.each do |path|
      url = "#{path}/feedback_chips/csv"
      get url
      assert_equal 404, last_response.status, url

      assert_no_difference 'Feedback::FeedbackChip.count' do
        post url, file: upload_file_csv('test_files/feedback/unit_feedback_chip.csv')
        assert_equal 404, last_response.status, url
      end
    end
  end

  def test_feedback_chip_exports_only_include_chips_from_the_requested_context
    unit, other_unit = FactoryBot.create_list(:unit, 2, with_students: false, task_count: 0, outcome_count: 1)
    task = FactoryBot.create(:task_definition, unit: unit, outcome_count: 1)
    outcome = unit.learning_outcomes.first
    task_outcome = task.learning_outcomes.first
    FactoryBot.create(:feedback_group_chip, learning_outcome_id: outcome.id, chip_text: 'Unit note')
    FactoryBot.create(:feedback_group_chip, learning_outcome_id: task_outcome.id, chip_text: 'Task note')
    FactoryBot.create(:feedback_group_chip, learning_outcome_id: other_unit.learning_outcomes.first.id, chip_text: 'Other note')
    add_auth_header_for user: unit.main_convenor_user

    {
      "/api/units/#{unit.id}/feedback_chips/csv" => ['Unit note'],
      "/api/units/#{unit.id}/feedback_chips/csv?includes_tlos=true" => ['Task note', 'Unit note'],
      "/api/task_definitions/#{task.id}/feedback_chips/csv" => ['Task note'],
      "/api/units/#{unit.id}/outcomes/#{outcome.id}/feedback_chips/csv" => ['Unit note'],
      "/api/task_definitions/#{task.id}/outcomes/#{task_outcome.id}/feedback_chips/csv" => ['Task note']
    }.each do |url, expected_texts|
      get url
      assert_equal 200, last_response.status, url
      assert_equal expected_texts, CSV.parse(last_response.body, headers: true)['chip_text'].sort, url
    end
  end
end
