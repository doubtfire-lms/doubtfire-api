# Puma can serve each request in a thread from an internal thread pool.
# The `threads` method setting takes two numbers: a minimum and maximum.
# Any libraries that use thread pools should be configured to match
# the maximum value specified for Puma. Default is set to 5 threads for minimum
# and maximum; this matches the default thread size of Active Record.
#
max_threads_count = ENV.fetch("RAILS_MAX_THREADS") { 5 }
min_threads_count = ENV.fetch("RAILS_MIN_THREADS") { max_threads_count }
threads min_threads_count, max_threads_count

# Specifies the `worker_timeout` threshold that Puma will use to wait before
# terminating a worker in development environments.
#
worker_timeout 3600 if ENV.fetch("RAILS_ENV", "development") == "development"

# Specifies the `port` that Puma will listen on to receive requests; default is 3000.
#
port ENV.fetch("PORT") { 3000 }

# Specifies the `environment` that Puma will run in.
#
environment ENV.fetch("RAILS_ENV") { "development" }

# Specifies the `pidfile` that Puma will use.
pidfile ENV.fetch("PIDFILE") { "tmp/pids/server.pid" }

# Specifies the number of `workers` to boot in clustered mode.
# Workers are forked web server processes. If using threads and workers together
# the concurrency of the application would be max `threads` * `workers`.
# Workers do not work on JRuby or Windows (both of which do not support
# processes).
#
# workers ENV.fetch("WEB_CONCURRENCY") { 2 }

# Use the `preload_app!` method when specifying a `workers` number.
# This directive tells Puma to first boot the application and load code
# before forking the application. This takes advantage of Copy On Write
# process behavior so workers use less memory.
#
# preload_app!

# Allow puma to be restarted by `rails restart` command.
plugin :tmp_restart

# Log thread usage and queueing to log/puma-stats.log; set PUMA_STATS_INTERVAL=0 to disable
puma_stats_interval = ENV.fetch("PUMA_STATS_INTERVAL") { ENV.fetch("RAILS_ENV", "development") == "production" ? 60 : 0 }.to_i
if puma_stats_interval.positive?
  require "json"
  require "logger"
  require "socket"

  after_booted do
    stats_log = Logger.new(File.join(Dir.pwd, "log", "puma-stats.log"), 7, 10 * 1024 * 1024)
    stats_log.formatter = ->(_severity, _time, _progname, message) { "#{message}\n" }
    host = Socket.gethostname

    Thread.new do
      Thread.current.name = "puma stats"
      loop do
        sleep puma_stats_interval
        stats = Puma.stats_hash
        workers = stats[:worker_status]&.map { |worker| worker[:last_status].merge(index: worker[:index]) } || [stats]
        line = {
          time: Time.now.utc.strftime("%FT%TZ"),
          host: host,
          workers: workers.size,
          booted: stats.fetch(:booted_workers, 1),
          max_threads: workers.sum { |w| w[:max_threads].to_i },
          busy: workers.sum { |w| w[:busy_threads].to_i },
          backlog: workers.sum { |w| w[:backlog].to_i },
          backlog_max: workers.map { |w| w[:backlog_max].to_i }.max,
          requests: workers.sum { |w| w[:requests_count].to_i },
          per_worker: workers.map { |w| w.slice(:index, :busy_threads, :backlog_max, :requests_count) }
        }
        stats_log.info(JSON.generate(line))
      rescue StandardError => e
        warn "puma stats: #{e.class}: #{e.message}"
      end
    end
  end
end
