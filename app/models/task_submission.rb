class TaskSubmission < ApplicationRecord
  belongs_to :task
  belongs_to :source_unit, class_name: 'Unit', optional: true
  belongs_to :assessor, class_name: 'User', optional: true
end
