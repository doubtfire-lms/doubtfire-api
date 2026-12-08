# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'time'

class SlowRequestWatchdog
  SAMPLE_INTERVAL_SECONDS = 5
  REPEAT_INTERVAL_SECONDS = 30
  STACK_FRAME_LIMIT = 40

  def initialize(app)
    @app = app
    @threshold_seconds = Integer(ENV.fetch('DF_SLOW_REQUEST_WATCHDOG_SECONDS', '0'))
    @mutex = Mutex.new
    @requests = {}
    @process_id = nil
  end

  def call(env)
    return @app.call(env) unless @threshold_seconds.positive?

    request = {
      id: SecureRandom.hex(8),
      thread: Thread.current,
      method: env['REQUEST_METHOD'].to_s,
      path: env['PATH_INFO'].to_s.slice(0, 256),
      started_at: Time.now.utc.iso8601(3),
      started_monotonic: monotonic_time,
      last_reported_monotonic: nil
    }
    registered = register(request)
    response = @app.call(env)
    status = response[0]
    response
  rescue StandardError => e
    error_class = e.class.name
    raise
  ensure
    finish(request, status, error_class) if registered
  end

  private

  def register(request)
    @mutex.synchronize do
      if @process_id != Process.pid
        @requests = {}
        Thread.new { monitor_requests }
        @process_id = Process.pid
      end

      @requests[request[:thread]] = request
    end
    true
  rescue StandardError => e
    warn "slow request watchdog registration failed: #{e.class}"
    false
  end

  def monitor_requests
    Thread.current.name = 'slow request watchdog'

    loop do
      sleep SAMPLE_INTERVAL_SECONDS
      report_slow_requests
    rescue StandardError => e
      warn "slow request watchdog sampling failed: #{e.class}"
    end
  end

  def report_slow_requests
    now = monotonic_time
    slow_requests = @mutex.synchronize do
      @requests.values.filter_map do |request|
        elapsed = now - request[:started_monotonic]
        next if elapsed < @threshold_seconds

        last_reported = request[:last_reported_monotonic]
        next if last_reported && now - last_reported < REPEAT_INTERVAL_SECONDS

        request[:last_reported_monotonic] = now
        [request, elapsed]
      end
    end

    slow_requests.each do |request, elapsed|
      next unless active?(request)

      stack = request[:thread].backtrace&.first(STACK_FRAME_LIMIT) || []
      next unless active?(request)

      log_event('slow_request_in_progress', request, elapsed, stack: stack)
    end
  end

  def finish(request, status, error_class)
    elapsed = monotonic_time - request[:started_monotonic]
    @mutex.synchronize do
      @requests.delete(request[:thread]) if @requests[request[:thread]].equal?(request)
    end
    return if elapsed < @threshold_seconds

    log_event('slow_request_completed', request, elapsed, status: status, error_class: error_class)
  rescue StandardError => e
    warn "slow request watchdog completion failed: #{e.class}"
  end

  def active?(request)
    @mutex.synchronize { @requests[request[:thread]].equal?(request) }
  end

  def log_event(event, request, elapsed, **details)
    Rails.logger.warn(JSON.generate({
      event: event,
      request_id: request[:id],
      started_at: request[:started_at],
      observed_at: Time.now.utc.iso8601(3),
      pid: Process.pid,
      thread_id: request[:thread].object_id,
      method: request[:method],
      path: request[:path],
      elapsed_seconds: elapsed.round(3)
    }.merge(details)))
  end

  def monotonic_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
