class DiscussionPrompt < ApplicationRecord

  belongs_to :task_definition, optional: true
  belongs_to :module_task_definition, optional: true
  belongs_to :project, optional: true
  belongs_to :created_by, class_name: 'User', optional: true

  validate :one_definition_owner?

  def one_definition_owner?
    return if task_definition_id.present? ^ module_task_definition_id.present?

    errors.add(:base, 'Discussion prompt must belong to one task definition')
  end

end
