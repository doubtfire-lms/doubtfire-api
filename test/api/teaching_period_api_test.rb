require 'test_helper'

class TeachingPeriodApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  # GET tests
  # Get teaching period
  def test_get_teaching_periods
    # The GET we are testing
    get '/api/teaching_periods'
    expected_data = TeachingPeriod.all

    assert_equal expected_data.count, last_response_body.count

    # What are the keys we expect in the data that match the model - so we can check these
    response_keys = %w[start_date year period end_date active_until]

    # Loop through all of the responses
    last_response_body.each do |data|
      # Find the matching teaching period, by id from response
      tp = TeachingPeriod.find(data['id'])
      # Match json with object
      assert_json_matches_model(tp, data, response_keys)
    end
  end

  # Get a teaching period's details
  def test_get_a_teaching_periods_details
    # create a dummy variable
    expected_tp = FactoryBot.create(:teaching_period)

    # perform the GET
    get "/api/teaching_periods/#{expected_tp.id}"
    actual_tp = last_response_body

    # Check if the call succeeds
    assert_equal 200, last_response.status

    # Check the returned details match as expected
    assert_equal actual_tp['period'], expected_tp.period
    assert_equal actual_tp['active_until'].to_date, expected_tp.active_until.to_date
    assert_equal actual_tp['start_date'].to_date, expected_tp.start_date.to_date
    assert_equal actual_tp['end_date'].to_date, expected_tp.end_date.to_date
  end

  def test_get_teaching_period_details_with_units_without_user
    tp = FactoryBot.create(:teaching_period)
    unit = FactoryBot.create(:unit, teaching_period: tp, with_students: false, stream_count: 0, tutorials: 0)

    get "/api/teaching_periods/#{tp.id}"

    assert_equal 200, last_response.status
    assert_equal([unit.id], last_response_body['units'].map { |u| u['id'] })
    assert_nil last_response_body['units'].first['my_role']
  end

  def test_get_teaching_period_details_ignores_username_without_token
    tp = FactoryBot.create(:teaching_period)
    unit = FactoryBot.create(:unit, teaching_period: tp, with_students: false, stream_count: 0, tutorials: 0)

    header 'username', unit.main_convenor_user.username
    get "/api/teaching_periods/#{tp.id}"

    assert_equal 200, last_response.status
    assert_nil last_response_body['units'].first['my_role']
  end

  def test_get_teaching_period_details_includes_role_when_authenticated
    tp = FactoryBot.create(:teaching_period)
    unit = FactoryBot.create(:unit, teaching_period: tp, with_students: false, stream_count: 0, tutorials: 0)

    add_auth_header_for(user: unit.main_convenor_user)
    get "/api/teaching_periods/#{tp.id}"

    assert_equal 200, last_response.status
    assert_equal 'Convenor', last_response_body['units'].first['my_role']
  end

  # PUT tests
  # Update break from teaching period
  def test_update_break_from_teaching_period
    tp = TeachingPeriod.first
    to_update = tp.breaks.first
    campus = FactoryBot.create(:campus)
    new_start_date = to_update.start_date + 1.day

    # Add username and auth_token to Header
    add_auth_header_for(user: FactoryBot.create(:user, :admin))

    # The api call we are testing
    put_json "/api/teaching_periods/#{tp.id}/breaks/#{to_update.id}", {
      start_date: new_start_date,
      number_of_days: 35,
      campus_ids: [campus.id]
    }

    to_update.reload
    assert_equal 35, to_update.number_of_days
    assert_equal [campus.id], to_update.campus_ids
    assert_equal new_start_date.to_date, to_update.start_date.to_date
  end

  def test_update_break_must_be_from_teaching_period
    tp = TeachingPeriod.first
    to_update = TeachingPeriod.last.breaks.first
    num_days = to_update.number_of_days

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # The api call we are testing
    put_json "/api/teaching_periods/#{tp.id}/breaks/#{to_update.id}", { number_of_days: num_days + 7 }

    assert_equal 404, last_response.status

    to_update.reload
    assert_equal num_days, to_update.number_of_days
  end

  # Replace a teaching period
  def test_put_teaching_period
    # a dummy teaching period
    tp = FactoryBot.create(:teaching_period)

    # data to replace
    replacement = FactoryBot.build(:teaching_period)
    replacement.last_teaching_date = replacement.end_date.to_date
    data_to_put = {
      teaching_period: replacement
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # Update teaching period with id = 1
    put_json "/api/teaching_periods/#{tp.id}", data_to_put

    # check if the POST get through
    assert_equal 200, last_response.status, last_response_body

    # check if the details posted match as expected
    response_keys = %w[period year start_date end_date active_until]
    tp_updated = tp.reload
    assert_json_matches_model(tp_updated, last_response_body, response_keys)
    assert_equal tp_updated.last_teaching_date.iso8601, last_response_body['last_teaching_date']

    # check if the details in the replaced teaching period match as data set to replace
    assert_equal data_to_put[:teaching_period]['period'], tp_updated.period
    assert_equal data_to_put[:teaching_period]['active_until'].to_date, tp_updated.active_until.to_date
    assert_equal data_to_put[:teaching_period]['start_date'].to_date, tp_updated.start_date.to_date
    assert_equal data_to_put[:teaching_period]['end_date'].to_date, tp_updated.end_date.to_date
    assert_equal data_to_put[:teaching_period]['last_teaching_date'], tp_updated.last_teaching_date
  end

  # Put teaching period using unauthorised account
  def test_student_cannot_put_teaching_period
    # A user with student role which does not have permission to put a teaching period
    user = FactoryBot.create(:user, :student)

    # Create a new teaching period
    teaching_period = FactoryBot.create(:teaching_period)

    # Number of teaching period before put new teaching period
    number_of_tp = TeachingPeriod.count

    # Create a dummy teaching period
    data_to_put = {
      teaching_period: FactoryBot.build(:teaching_period)
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: user)

    # Perform PUT, but the student user does not have permissions to put it
    put_json "/api/teaching_periods/#{teaching_period.id}", data_to_put

    # Check if the put does not get through
    assert_equal 403, last_response.status

    # Check if the number of teaching period is same as initially
    assert_equal TeachingPeriod.count, number_of_tp
  end

  # POST tests
  # Post teaching period
  def test_post_teaching_period
    # the number of teaching period before post
    number_of_tp = TeachingPeriod.count

    # the dummy teaching period that we want to post/create
    data_to_post = {
      teaching_period: FactoryBot.build(:teaching_period)
    }

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # perform the POST
    post_json '/api/teaching_periods', data_to_post

    # check if the POST get through
    assert_equal 201, last_response.status

    # check if the details posted match as expected
    response_keys = %w[period year start_date end_date active_until]
    teaching_period = TeachingPeriod.find(last_response_body['id'])
    assert_json_matches_model(teaching_period, last_response_body, response_keys)

    # check if the details in the newly created teaching period match as the pre-set data
    assert_equal data_to_post[:teaching_period]['period'], teaching_period.period
    assert_equal data_to_post[:teaching_period]['active_until'].to_date, teaching_period.active_until.to_date
    assert_equal data_to_post[:teaching_period]['start_date'].to_date, teaching_period.start_date.to_date
    assert_equal data_to_post[:teaching_period]['end_date'].to_date, teaching_period.end_date.to_date

    # check if one more teaching period is created
    assert_equal TeachingPeriod.count, number_of_tp + 1
  end

  # DELETE tests
  # Delete a teaching period
  def test_delete_teaching_period
    # create a dummy teaching period
    teaching_period = FactoryBot.create(:teaching_period)
    id_of_tp = teaching_period.id

    # number of teaching periods before delete
    number_of_tp = TeachingPeriod.count

    # Add username and auth_token to Header
    add_auth_header_for(user: User.first)

    # perform the delete
    delete_json "/api/teaching_periods/#{teaching_period.id}"

    # Check if the delete get through
    assert_equal 200, last_response.status

    # Check if the number of teaching period reduces by 1
    assert_equal TeachingPeriod.count, number_of_tp - 1

    # Check that you can't find the deleted id
    assert_not TeachingPeriod.exists?(id_of_tp)
  end

  # Delete a teaching period using unauthorised account
  def test_student_cannot_delete_teaching_period
    # A user with student role which does not have permision to delete a teaching period
    user = FactoryBot.build(:user, :student)

    # Teaching period to delete
    teaching_period = FactoryBot.create(:teaching_period)
    id_of_tp = teaching_period.id

    # Number of teaching periods before deletion
    number_of_tp = TeachingPeriod.count

    # Add username and auth_token to Header
    add_auth_header_for(user: user)

    # perform the delete
    delete_json "/api/teaching_periods/#{id_of_tp}"

    # check if the delete does not get through
    assert_equal 403, last_response.status

    # check if the number of teaching period is still the same
    assert_equal TeachingPeriod.count, number_of_tp

    # Check that you still can find the deleted id
    assert TeachingPeriod.exists?(id_of_tp)
  end
end
