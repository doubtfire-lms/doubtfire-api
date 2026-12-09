# frozen_string_literal: true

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

    result = usage.merge(
      usedGb: (usage[:usedBytes].to_f / 1024 / 1024 / 1024).round(2),
      calculatedAt: Time.current.iso8601,
      durationSeconds: (Time.current - started).round
    )
    Sidekiq.redis { |redis| redis.set(CACHE_KEY, result.to_json) }
    logger.info "Student work usage: #{result[:usedGb]} GB (#{result[:durationSeconds]}s)"
  rescue StandardError => e
    logger.error e
    raise e
  end
end
