class TaskEngagement < ApplicationRecord
  belongs_to :task, optional: false

  scope :staff_assessments, lambda {
    outcomes = [
      TaskStatus.complete, TaskStatus.fix_and_resubmit, TaskStatus.feedback_exceeded,
      TaskStatus.redo, TaskStatus.discuss, TaskStatus.rediscuss,
      TaskStatus.attention_required, TaskStatus.demonstrate, TaskStatus.fail
    ]
    where(engagement: outcomes.map(&:name))
  }
end
