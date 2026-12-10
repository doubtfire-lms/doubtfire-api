# frozen_string_literal: true

class RemoveModuleTaskPlacementJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel',
                  lock: :until_module_placement_succeeds,
                  lock_prefix: 'uniquejobs:module-placement',
                  unique_across_workers: true,
                  lock_args_method: ->(args) { args.values_at(0, 2) },
                  on_conflict: :raise

  def perform(unit_id, placement_id, _definition_id = nil)
    unit = Unit.find_by(id: unit_id, learning_module: false)
    return unless unit

    unit.with_lock do
      placement = unit.task_definitions.where.not(module_task_definition_id: nil).lock.find_by(id: placement_id)
      placement&.destroy!
    end
  end
end
