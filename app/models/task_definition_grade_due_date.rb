class TaskDefinitionGradeDueDate < ApplicationRecord
  include ProgramRecord

  belongs_to :task_definition
end
