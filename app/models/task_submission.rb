class TaskSubmission < ApplicationRecord
  belongs_to :task, optional: true
  belongs_to :module_task, optional: true
  belongs_to :source_unit, class_name: 'Unit', optional: true
  belongs_to :assessor, class_name: 'User', optional: true

  validate :exactly_one_owner

  private

  def exactly_one_owner
    return if task_id.present? ^ module_task_id.present?

    errors.add(:base, 'submission must belong to a task or a module task')
  end
end
