# frozen_string_literal: true

module DashboardReports
  def self.cache
    return Rails.cache if Rails.env.test? || Rails.cache.is_a?(ActiveSupport::Cache::RedisCacheStore)

    # If Rails only has a local store, share reports through the configured Sidekiq Redis.
    @cache ||= ActiveSupport::Cache::RedisCacheStore.new(url: ENV.fetch('DF_REDIS_SIDEKIQ_URL', 'redis://localhost:6379/1'))
  end

  # Include the marking window after teaching ends, up to the period's active-until date.
  def self.scheduled_units
    now = Time.current
    Unit.set_active.left_joins(:teaching_period)
        .where('units.start_date <= ?', now)
        .where('teaching_periods.active_until > ? OR (units.teaching_period_id IS NULL AND units.end_date >= ?)', now, now.to_date)
  end
end
