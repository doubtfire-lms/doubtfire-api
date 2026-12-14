# frozen_string_literal: true

require 'test_helper'

class SidekiqWebThemeTest < ActionDispatch::IntegrationTest
  test 'Sidekiq loads the local theme after its own stylesheet' do
    get '/sidekiq/metrics'
    assert_response :success
    assert_select 'head link[rel="stylesheet"] ~ link[rel="stylesheet"][href="/sidekiq/ontrack.css"]', count: 1

    get '/sidekiq/ontrack.css'
    assert_response :success
    assert_equal 'text/css', response.media_type
    assert_includes response.headers['Cache-Control'], 'no-cache'
  end
end
