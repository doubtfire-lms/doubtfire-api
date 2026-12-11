# frozen_string_literal: true

class RefreshUnitProjectTaskStatsJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel'

  def perform(unit_id, target_grades = nil, new_placement_ids = [])
    projects = Project.where(unit_id: unit_id, enrolled: true)
    projects = projects.where(target_grade: target_grades) if target_grades
    if new_placement_ids.any?
      # Wait for the import transaction. Its backfills count students who have shared work.
      source_ids = Unit.transaction do
        unit = Unit.lock.find_by(id: unit_id)
        unit.task_definitions.where(id: new_placement_ids).pluck(:module_task_definition_id) if unit
      end
      return if source_ids.blank?

      students_with_work = Project.joins(:tasks).where(tasks: { task_definition_id: source_ids }).select(:user_id)
      projects = projects.where.not(user_id: students_with_work)
    end
    projects.find_each do |project|
      project.with_lock { project.update_task_stats }
    end
  end
end
