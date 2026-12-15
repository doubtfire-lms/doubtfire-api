require 'test_helper'

class TutorialStreamApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def test_convenor_can_set_and_change_category_independently_of_activity_type
    unit = FactoryBot.create(:unit, with_students: false, task_count: 0)
    activity_type = FactoryBot.create(:activity_type, name: 'Studio', abbreviation: 'STD')
    add_auth_header_for(user: unit.main_convenor_user)
    path = "/api/units/#{unit.id}/tutorial_streams"

    post_json path, { activity_type_abbr: activity_type.abbreviation, category: 'timetable' }
    assert_equal 201, last_response.status, last_response.body
    assert_equal 'timetable', last_response_body['category']
    stream = unit.tutorial_streams.find(last_response_body['id'])
    assert_predicate stream, :timetable?

    put_json "#{path}/#{stream.abbreviation}", { category: 'feedback' }
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'feedback', last_response_body['category']
    assert_equal activity_type, stream.reload.activity_type

    put_json "#{path}/#{stream.abbreviation}", { name: 'Studio feedback' }
    assert_equal 200, last_response.status, last_response.body
    assert_predicate stream.reload, :feedback?

    put_json "#{path}/#{stream.abbreviation}", { category: 'unknown' }
    assert_equal 400, last_response.status
    assert_predicate stream.reload, :feedback?
  end

  def test_create_checks_uniqueness
    unit = FactoryBot.create(:unit)
    activity_type = ActivityType.first

    assert activity_type.present?

    # Add username and auth_token to Header
    add_auth_header_for(user: unit.main_convenor_user)

    assert_equal 0, unit.tutorial_streams.count
    post_json "/api/units/#{unit.id}/tutorial_streams", { activity_type_abbr: activity_type.abbreviation }
    assert_equal 201, last_response.status
    post_json "/api/units/#{unit.id}/tutorial_streams", { activity_type_abbr: activity_type.abbreviation }
    assert_equal 201, last_response.status

    unit.reload
    assert_equal 2, unit.tutorial_streams.count

    delete_json "/api/units/#{unit.id}/tutorial_streams/#{unit.tutorial_streams.first.abbreviation}"

    assert_equal 1, unit.tutorial_streams.count
    assert_equal 200, last_response.status
    post_json "/api/units/#{unit.id}/tutorial_streams", { activity_type_abbr: activity_type.abbreviation }
    assert_equal 201, last_response.status
  end
end
