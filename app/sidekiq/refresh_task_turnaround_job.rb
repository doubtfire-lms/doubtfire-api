# frozen_string_literal: true

class RefreshTaskTurnaroundJob
  include Sidekiq::Job

  # Scheduled refreshes and concurrent dashboard misses share one lock per unit.
  sidekiq_options queue: 'parallel', lock: :until_executed, lock_ttl: 15.minutes.to_i, on_conflict: :log, retry: 1

  def self.cached_rows(unit_id)
    DashboardReports.cache.read(cache_key(unit_id))
  end

  def self.cache_key(unit_id)
    "doubtfire:#{Rails.env}:task_turnaround:v1:#{unit_id}"
  end

  def perform(unit_id = nil)
    if unit_id.nil?
      DashboardReports.scheduled_units.pluck(:id).each { |id| self.class.perform_async(id) }
      return
    end

    # A dashboard can request a cold report even after the teaching period ends.
    unit = Unit.find_by(id: unit_id)
    return unless unit

    rows = TaskTurnaroundReport.new(unit).rows
    # Replace the previous report only after a successful calculation.
    return if DashboardReports.cache.write(self.class.cache_key(unit.id), rows, expires_in: 1.hour)

    raise "Could not cache task turnaround for unit #{unit.id}"
  end
end
