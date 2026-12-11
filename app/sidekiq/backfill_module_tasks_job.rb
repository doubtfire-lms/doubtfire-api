# frozen_string_literal: true

class BackfillModuleTasksJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel',
                  lock: :until_module_placement_succeeds,
                  lock_prefix: 'uniquejobs:module-placement',
                  unique_across_workers: true,
                  lock_args_method: ->(args) { args.values_at(0, 2) },
                  on_conflict: :raise

  def self.enqueue_for(placement)
    perform_async(placement.unit_id, [placement.id], placement.module_task_definition_id)
  rescue SidekiqUniqueJobs::Conflict
    # A queued or running backfill already covers this placement.
    nil
  end

  def self.pending?(unit_id, definition_id)
    item = get_sidekiq_options.merge('class' => name, 'args' => [unit_id, [], definition_id])
    digest = SidekiqUniqueJobs::Job.add_digest(item).fetch('lock_digest')
    lock_key = SidekiqUniqueJobs::Key.new(digest).locked
    SidekiqUniqueJobs::Redis::Hash.new(lock_key).exist?
  end

  def perform(unit_id, placement_ids, _definition_id = nil)
    unit = Unit.find_by(id: unit_id, learning_module: false)
    return unless unit

    # Use the same unit lock as import and deletion while checking placement IDs.
    placement_ids = unit.with_lock do
      unit.task_definitions.where(id: placement_ids).where.not(module_task_definition_id: nil).ids
    end
    projects = unit.projects.where(enrolled: true)
    unit.task_definitions.where(id: placement_ids).find_each do |placement|
      linked_projects = Task.where(task_definition: placement).where.not(project_id: nil).select(:project_id)
      missing_projects = projects.where.not(id: linked_projects)
      shared_tasks = Task.joins(:project).includes(:project)
                         .where(task_definition_id: placement.module_task_definition_id, projects: { user_id: missing_projects.select(:user_id) })
      shared_tasks.find_each do |shared|
        project = projects.find_by(user_id: shared.project.user_id)
        project&.link_module_task!(placement, shared)
      end
    end
  end
end
