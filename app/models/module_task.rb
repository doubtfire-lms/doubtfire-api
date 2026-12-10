class ModuleTask < ApplicationRecord
  belongs_to :user
  belongs_to :module_task_definition, class_name: 'TaskDefinition', inverse_of: :module_tasks
  belongs_to :task_status

  has_many :tasks, dependent: :restrict_with_error
  has_many :task_submissions, dependent: :restrict_with_error
  has_many :submission_histories, dependent: :restrict_with_error
  has_many :task_comments, dependent: :restrict_with_error

  validates :module_task_definition_id, uniqueness: { scope: :user_id }
  validate :status_cannot_be_time_exceeded
  validate :definition_belongs_to_learning_module

  def status
    task_status.status_key
  end

  def storage_identifier
    "module-task-#{id}"
  end

  def self.for_project_task!(project, task_definition)
    find_or_create_by!(user: project.student, module_task_definition_id: task_definition.module_task_definition_id) do |module_task|
      module_task.task_status = TaskStatus.not_started
    end
  rescue ActiveRecord::RecordInvalid => e
    raise unless e.record.errors.of_kind?(:module_task_definition_id, :taken)

    lock.find_by!(user: project.student, module_task_definition_id: task_definition.module_task_definition_id)
  end

  private

  def definition_belongs_to_learning_module
    return if module_task_definition&.module_source?

    errors.add(:module_task_definition, 'must belong to a learning module')
  end

  def status_cannot_be_time_exceeded
    return unless [TaskStatus.time_exceeded, TaskStatus.assess_in_portfolio].include?(task_status)

    errors.add(:task_status, 'cannot be a unit deadline status for a shared module task')
  end
end
