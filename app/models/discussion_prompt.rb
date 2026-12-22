class DiscussionPrompt < ApplicationRecord
  include ProgramRecord

  belongs_to :task_definition, optional: true
  belongs_to :project, optional: true
  belongs_to :created_by, class_name: 'User', optional: true

end
