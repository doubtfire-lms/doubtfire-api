require 'test_helper'

class SidekiqApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def test_job_status_exposes_current_and_legacy_timestamps
    user = FactoryBot.create(:user)
    add_auth_header_for(user: user)

    timestamp_formats = [
      [{ 'enqueued_at' => '1700000000', 'started_at' => '1700000005', 'updated_at' => '1700000010', 'update_time' => '1700000007' }, '1700000000'],
      [{ 'working_at' => '1700000005', 'update_time' => '1700000010' }, '1700000005'],
      [{ 'started_at' => '1700000005', 'updated_at' => '1700000010' }, '1700000005']
    ]

    timestamp_formats.each do |timestamps, created_at|
      Sidekiq::Status.stub(:get_all, timestamps) do
        Sidekiq::Status.stub(:get, user.id.to_s) do
          get '/api/sidekiq/example-job'

          assert_equal 200, last_response.status, last_response.inspect
          assert_equal created_at, last_response_body['created_at']
          assert_equal '1700000010', last_response_body['updated_at']
        end
      end
    end
  end
end
