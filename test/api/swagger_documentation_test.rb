require 'test_helper'

class SwaggerDocumentationTest < ActiveSupport::TestCase
  include Rack::Test::Methods

  def app
    Rails.application
  end

  def test_swagger_document_includes_sidekiq_job_entity
    get '/api/swagger_doc.json'

    assert_equal 200, last_response.status, last_response.body

    document = JSON.parse(last_response.body)
    definitions = document.fetch('definitions')
    assert definitions.keys.any? { |name| name.end_with?('SidekiqJobEntity') },
           'Swagger document should include the Sidekiq job response schema'
  end
end
