require 'base64'
require 'uri'

# Accepts browser Sentry envelopes and hands them to Sidekiq, so Puma threads never wait on Sentry.
class SentryTunnelMiddleware
  PATH = '/api/client-reports'.freeze
  # Drop envelopes rather than let a Sentry outage pile them up in Redis.
  MAX_QUEUED = 1000

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless env['REQUEST_METHOD'] == 'POST' && env['PATH_INFO'] == PATH

    enqueue_envelope(env)
    [204, {}, []]
  end

  private

  def enqueue_envelope(env)
    envelope_url = sentry_envelope_url
    return if envelope_url.blank?

    body = env['rack.input'].read
    return if body.blank?
    return if Sidekiq::Queue.new(ForwardSentryEnvelopeJob::QUEUE).size >= MAX_QUEUED

    ForwardSentryEnvelopeJob.perform_async(
      envelope_url,
      Base64.strict_encode64(body),
      env['CONTENT_TYPE'].presence || 'application/x-sentry-envelope',
      env['HTTP_CONTENT_ENCODING'].presence
    )
  rescue StandardError => e
    Rails.logger.warn "Unable to queue Sentry envelope: #{e.class}"
  end

  def sentry_envelope_url
    dsn = ENV.fetch('SENTRY_DSN', nil)
    return nil if dsn.blank?

    uri = URI.parse(dsn)
    project_id = uri.path.delete_prefix('/')
    public_key = uri.user
    return nil if project_id.blank? || public_key.blank?

    "#{uri.scheme}://#{uri.host}/api/#{project_id}/envelope/?sentry_key=#{URI.encode_www_form_component(public_key)}"
  rescue URI::InvalidURIError
    nil
  end
end
