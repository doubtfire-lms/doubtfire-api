# frozen_string_literal: true

class RefreshUnitProjectTaskStatsJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel'

  def perform(unit_id)
    Project.where(unit_id: unit_id, enrolled: true).find_each do |project|
      project.with_lock { project.update_task_stats }
    end
  end
end
