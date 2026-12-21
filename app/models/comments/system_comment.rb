class SystemComment < TaskComment
  # Keep the text content type so existing clients can display the message.
  validates :source, presence: true
  validate { errors.add(:user, 'must be the system author') unless user&.system? }

  # The system author has no project role. Only link to a report on this task.
  def valid_reply_to?
    return if reply_to_id.blank?

    unless source == 'overseer_failed' && AssessmentComment.exists?(id: reply_to_id, task_id: task_id)
      errors.add(:reply_to_id, 'must reference an Overseer report on this task')
    end
  end
end
