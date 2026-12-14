# frozen_string_literal: true

class ReconcileModuleTaskLinksJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel'

  def perform
    # Recover if a reactivation was interrupted after committing the enrolment change.
    ModuleTaskSync.resume_frozen_tasks!(Task.joins(:project).merge(Project.active_for_modules))
    missing_links = ModuleTaskPlacement.with_missing_links(TaskDefinition.all)
    Unit.active_for_modules.where(id: missing_links.select(:unit_id)).find_each do |unit|
      # Keep the placement present while the backfill acquires its existing Sidekiq lock.
      unit.with_lock do
        next unless Unit.active_for_modules.exists?(unit.id)

        missing_links.where(unit_id: unit.id).find_each { |placement| BackfillModuleTasksJob.enqueue_for(placement) }
      end
    end
  end
end
