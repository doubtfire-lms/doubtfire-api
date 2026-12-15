# frozen_string_literal: true

require 'test_helper'

class TiiCredentialAlertJobTest < ActiveSupport::TestCase
  include TestHelpers::TiiTestHelper

  def test_eula_credential_error_queues_an_admin_email
    original_recipient = Doubtfire::Application.config.email_errors_to
    Doubtfire::Application.config.email_errors_to = 'ops@example.com'
    clear_tii_eula
    eula_version_stub = stub_request(:get, "https://#{ENV.fetch('TCA_HOST', nil)}/api/v1/eula/latest")
                        .with(tii_headers)
                        .to_return(status: 403, body: 'Invalid credentials')

    assert_difference -> { TiiCredentialAlertJob.jobs.size }, 1 do
      assert_no_difference -> { ActionMailer::Base.deliveries.size } do
        assert_nil TurnItIn.eula_version
      end
    end
    assert_requested eula_version_stub

    assert_difference -> { ActionMailer::Base.deliveries.size }, 1 do
      TiiCredentialAlertJob.drain
    end
    mail = ActionMailer::Base.deliveries.last
    assert_equal ['ops@example.com'], mail.to
    assert_includes mail.subject, 'TII Credentials'
    assert_includes mail.body.decoded, 'TII Error:'
  ensure
    Doubtfire::Application.config.email_errors_to = original_recipient
  end
end
