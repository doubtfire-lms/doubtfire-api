# frozen_string_literal: true

require 'base64'
require 'rest-client'

# Forwards a browser Sentry envelope received by SentryTunnelMiddleware.
class ForwardSentryEnvelopeJob
  include Sidekiq::Job

  QUEUE = 'telemetry'

  # Telemetry is best effort: a stale envelope is not worth retrying.
  sidekiq_options queue: QUEUE, retry: false

  def perform(envelope_url, encoded_body, content_type, content_encoding = nil)
    headers = { content_type: content_type }
    headers[:content_encoding] = content_encoding if content_encoding.present?

    RestClient::Request.execute(
      method: :post,
      url: envelope_url,
      payload: Base64.strict_decode64(encoded_body),
      headers: headers,
      timeout: 5,
      open_timeout: 2
    )
  rescue RestClient::ExceptionWithResponse => e
    logger.warn "Unable to forward Sentry envelope: #{e.class} #{e.response&.code}"
  rescue RestClient::Exception, SocketError, Timeout::Error => e
    logger.warn "Unable to forward Sentry envelope: #{e.class}"
  end
end
