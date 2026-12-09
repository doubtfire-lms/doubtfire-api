class ModuleTaskPrerequisite < ApplicationRecord
  REQUIRED_STATES = %w[submitted complete].freeze

  belongs_to :module_task_definition
  belongs_to :prerequisite, class_name: 'ModuleTaskDefinition'

  validates :required_state, inclusion: { in: REQUIRED_STATES }
  validates :prerequisite_id, uniqueness: { scope: :module_task_definition_id }
  validate :no_cycle

  private

  def no_cycle
    return if module_task_definition_id.nil? || prerequisite_id.nil?

    pending = [prerequisite_id]
    visited = {}

    until pending.empty?
      current_id = pending.pop
      next if visited[current_id]

      if current_id == module_task_definition_id
        errors.add(:prerequisite, 'would create a prerequisite cycle')
        return
      end

      visited[current_id] = true
      pending.concat(self.class.where(module_task_definition_id: current_id).where.not(id: id).pluck(:prerequisite_id))
    end
  end
end
