# frozen_string_literal: true

class RefreshTaWorkloadJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel', lock: :until_executed, lock_ttl: 15.minutes.to_i, on_conflict: :log, retry: 1

  def perform(unit_id = nil)
    if unit_id.nil?
      DashboardReports.scheduled_units.pluck(:id).each { |id| self.class.perform_async(id) }
      return
    end

    # A unit can become inactive between scheduling and execution.
    unit = DashboardReports.scheduled_units.find_by(id: unit_id)
    return unless unit

    zones = [Time.find_zone(ENV.fetch('TZ', nil)) || Time.zone]
    zones.concat(unit.convenors.joins(:user).distinct.pluck('users.timezone').filter_map { |name| Time.find_zone(name) })
    zones.map { |zone| TaWorkloadReport.new(unit, zone) }.uniq(&:cache_key).each(&:refresh!)
  end
end
