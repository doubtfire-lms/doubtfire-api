class TaskPrerequisite < ApplicationRecord
  belongs_to :task_definition
  belongs_to :prerequisite, class_name: "TaskDefinition"

  def met_for?(project, tasks_by_definition: nil)
    task = tasks_by_definition ? tasks_by_definition[prerequisite_id] : project.tasks.find_by(task_definition_id: prerequisite_id)
    return false unless task&.ready_or_complete?

    Task::PREREQUISITE_STATUS_LEVELS[task.status] >=
      Task::PREREQUISITE_STATUS_LEVELS[TaskStatus.find(task_status_id).status_key]
  end

  # validate :prerequisite_due_date_not_after_task
  validate :cannot_be_its_own_prerequisite
  validate :no_reverse_prerequisite
  validates :prerequisite_id, uniqueness: { scope: :task_definition_id, message: "already exists for this task" }
  validate :same_unit
  validate :no_module_prerequisite_for_local_task, if: -> { will_save_change_to_task_definition_id? || will_save_change_to_prerequisite_id? }
  validate :prerequisite_grade_not_higher, unless: :module_placement_prerequisite?
  validate :no_module_prerequisite_cycle, if: -> { task_definition&.module_source? }
  validate :complete_not_required_for_portfolio_only_prerequisite

  after_save :refresh_module_placements
  after_destroy :refresh_module_placements

  def module_placement_prerequisite?
    task_definition&.module_task_definition_id.present? && prerequisite&.module_task_definition_id.present?
  end

  def no_module_prerequisite_for_local_task
    return unless prerequisite&.module_task_definition_id? && !task_definition&.module_task_definition_id?

    errors.add(:base, 'Module tasks cannot be prerequisites for regular teaching unit tasks')
  end

  def no_module_prerequisite_cycle
    pending = [prerequisite_id]
    visited = Set.new

    while (id = pending.pop)
      if id == task_definition_id
        errors.add(:prerequisite, 'would introduce a circular prerequisite')
        return
      end
      next unless visited.add?(id)

      pending.concat(TaskPrerequisite.where(task_definition_id: id).pluck(:prerequisite_id))
    end
  end

  def refresh_module_placements
    return if destroyed_by_association || !task_definition&.module_source?

    ModuleTaskPlacement.refresh_prerequisites!(task_definition)
  end

  def prerequisite_due_date_not_after_task
    return unless task_definition && prerequisite
    if prerequisite.target_date > task_definition.target_date
      errors.add(:prerequisite, "due date cannot be later than the task definition's due date")
    end
  end

  def no_reverse_prerequisite
    if TaskPrerequisite.exists?(task_definition: prerequisite, prerequisite: task_definition)
      errors.add(:base, "reverse prerequisite already exists")
    end
  end

  def cannot_be_its_own_prerequisite
    if task_definition_id == prerequisite_id
      errors.add(:prerequisite, "cannot be the same as the task definition")
    end
  end

  def same_unit
    if task_definition.unit_id != prerequisite.unit_id
      errors.add(:base, "task definition and prerequisite must belong to the same unit")
    end
  end

  # Prevent HD tasks being set as a prerequisite for a Pass task
  def prerequisite_grade_not_higher
    return if prerequisite.nil? || task_definition.nil?

    if prerequisite.target_grade.present? && task_definition.target_grade.present? &&
       prerequisite.target_grade > task_definition.target_grade
      errors.add(:base, "Prerequisite can not have a higher target grade")
    end
  end

  def complete_not_required_for_portfolio_only_prerequisite
    return unless prerequisite&.assess_in_portfolio_only? && task_status_id == TaskStatus.complete.id

    errors.add(:base, "Prerequisite #{prerequisite.abbreviation} is assessed in portfolio only and cannot be required to be complete")
  end
end
