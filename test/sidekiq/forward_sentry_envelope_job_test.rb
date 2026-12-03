# frozen_string_literal: true

require 'test_helper'

class ForwardSentryEnvelopeJobTest < ActiveSupport::TestCase
  ENVELOPE_URL = 'https://sentry.example.com/api/42/envelope/?sentry_key=abc'

  def test_forwards_decoded_envelope_with_headers
    # Replay items are compressed binary, so the body must survive the Base64 round trip byte for byte
    body = "{\"event_id\":\"1\"}\n#{Zlib::Deflate.deflate('replay')}".b
    request = stub_request(:post, ENVELOPE_URL)
              .with(body: body, headers: { 'Content-Type' => 'application/x-sentry-envelope', 'Content-Encoding' => 'gzip' })
              .to_return(status: 200)

    ForwardSentryEnvelopeJob.new.perform(ENVELOPE_URL, Base64.strict_encode64(body), 'application/x-sentry-envelope', 'gzip')

    assert_requested request
  end

  def test_omits_content_encoding_when_absent
    request = stub_request(:post, ENVELOPE_URL)
              .with { |req| !req.headers.key?('Content-Encoding') }
              .to_return(status: 200)

    ForwardSentryEnvelopeJob.new.perform(ENVELOPE_URL, Base64.strict_encode64('envelope'), 'application/x-sentry-envelope')

    assert_requested request
  end

  def test_swallows_sentry_errors_and_timeouts
    stub_request(:post, ENVELOPE_URL).to_return(status: 429).then.to_timeout

    2.times do
      assert_nothing_raised do
        ForwardSentryEnvelopeJob.new.perform(ENVELOPE_URL, Base64.strict_encode64('envelope'), 'application/x-sentry-envelope')
      end
    end
  end
end
