# frozen_string_literal: true

class RefreshTaskTurnaroundJob
  include Sidekiq::Job

  # Scheduled refreshes and concurrent dashboard misses share one lock per unit.
  sidekiq_options queue: 'parallel', lock: :until_executed, lock_ttl: 15.minutes.to_i, on_conflict: :log, retry: 1

  def self.cached_rows(unit_id)
    cache.read(cache_key(unit_id))
  end

  def self.cache_key(unit_id)
    "doubtfire:#{Rails.env}:task_turnaround:v1:#{unit_id}"
  end

  def self.cache
    return Rails.cache if Rails.env.test? || Rails.cache.is_a?(ActiveSupport::Cache::RedisCacheStore)

    # If Rails only has a local store, share the report through the configured Sidekiq Redis.
    @cache ||= ActiveSupport::Cache::RedisCacheStore.new(url: ENV.fetch('DF_REDIS_SIDEKIQ_URL', 'redis://localhost:6379/1'))
  end

  def perform(unit_id = nil)
    if unit_id.nil?
      scheduled_units.pluck(:id).each { |id| self.class.perform_async(id) }
      return
    end

    # A dashboard can request a cold report even after the teaching period ends.
    unit = Unit.find_by(id: unit_id)
    return unless unit

    rows = TaskTurnaroundReport.new(unit).rows
    # Replace the previous report only after a successful calculation.
    return if self.class.cache.write(self.class.cache_key(unit.id), rows, expires_in: 1.hour)

    raise "Could not cache task turnaround for unit #{unit.id}"
  end

  private

  def scheduled_units
    now = Time.current
    Unit.set_active.left_joins(:teaching_period)
        .where('units.start_date <= ?', now)
        .where('teaching_periods.active_until > ? OR (units.teaching_period_id IS NULL AND units.end_date >= ?)', now, now.to_date)
  end
end
