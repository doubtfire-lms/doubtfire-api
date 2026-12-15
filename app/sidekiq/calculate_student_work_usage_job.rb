# frozen_string_literal: true

require 'zip'

class CalculateStudentWorkUsageJob
  include Sidekiq::Job
  include LogHelper

  # Kept in Sidekiq's Redis so Puma can read it whatever Rails.cache is configured as.
  CACHE_KEY = 'doubtfire:student_work_usage'

  sidekiq_options queue: 'parallel',
                  lock: :until_executed,
                  on_conflict: :log,
                  retry: false

  def self.cached
    json = Sidekiq.redis { |redis| redis.get(CACHE_KEY) }
    json.present? ? JSON.parse(json) : nil
  rescue StandardError => e
    Rails.logger.warn("Could not read student work usage: #{e.class}: #{e.message}")
    nil
  end

  def perform
    dir = Doubtfire::Application.config.student_work_dir
    started = Time.current

    usage = StudentWorkUsageScanner.new(root: dir).scan

    calculated_at = Time.current
    result = usage.merge(calculatedAt: calculated_at.iso8601, durationSeconds: (calculated_at - started).round)

    # Keep the daily history even if Redis is unavailable after a long scan.
    begin
      Sidekiq.redis { |redis| redis.set(CACHE_KEY, result.to_json) }
    ensure
      write_snapshot(dir, calculated_at, result)
    end

    logger.info "Current student work files: #{(usage[:currentBytes].to_f / 1024 / 1024 / 1024).round(2)} GB (#{result[:durationSeconds]}s)"
  rescue StandardError => e
    logger.error e
    raise e
  end

  private

  def write_snapshot(root, calculated_at, result)
    directory = File.join(root, 'file-system-stats')
    timestamp = calculated_at.utc.strftime('%Y-%m-%dT%H%M%SZ')
    name = "student-work-#{timestamp}-#{SecureRandom.hex(4)}"
    json = result.merge(filesystem: filesystem_usage(root)).to_json

    FileUtils.mkdir_p(directory)
    Zip::File.open(File.join(directory, 'student-work-usage.zip'), create: true) do |zip|
      zip.get_output_stream("#{name}.json") { |stream| stream.write(json) }
    end
  end

  def filesystem_usage(root)
    stat = Sys::Filesystem.stat(root)
    { usedBytes: stat.bytes_used, availableBytes: stat.bytes_available, totalBytes: stat.bytes_total }
  rescue Sys::Filesystem::Error => e
    logger.warn("Could not read student work filesystem usage: #{e.message}")
    nil
  end
end
