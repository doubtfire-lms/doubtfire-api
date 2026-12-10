# frozen_string_literal: true

class RemoveModuleTaskPlacementJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel', lock: :until_executed

  def perform(unit_id, placement_id)
    unit = Unit.find_by(id: unit_id, learning_module: false)
    return unless unit

    unit.with_lock do
      placement = unit.task_definitions.where.not(module_task_definition_id: nil).find_by(id: placement_id)
      placement&.destroy!
    end
  end
end
