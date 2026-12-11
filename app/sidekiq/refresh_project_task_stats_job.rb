# frozen_string_literal: true

class RefreshProjectTaskStatsJob
  include Sidekiq::Job

  # Several new links can share a queued refresh. A link committed during a refresh can queue the next one.
  sidekiq_options queue: 'parallel', lock: :until_executing, on_conflict: :log

  def perform(project_id)
    project = Project.find_by(id: project_id)
    project&.with_lock { project.update_task_stats if project.enrolled? }
  end
end
