# frozen_string_literal: true

class BackfillModuleTasksJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel'

  def perform(unit_id, placement_ids)
    Project.where(unit_id: unit_id, enrolled: true).find_each do |project|
      backfill_project(project.id, placement_ids)
    end
  end

  private

  def backfill_project(project_id, placement_ids)
    Project.transaction do
      project = Project.lock.find_by(id: project_id, enrolled: true)
      next unless project

      placements = project.unit.task_definitions.where(id: placement_ids).where.not(module_task_definition_id: nil).order(:id).lock.to_a
      next if placements.empty?

      placements.each do |placement|
        next if project.task_for_task_definition(placement)

        raise ActiveRecord::RecordNotSaved, "Could not create module task for project #{project.id}"
      end
      project.update_task_stats
    end
  end
end
