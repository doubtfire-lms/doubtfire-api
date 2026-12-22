module Entities
  class GroupPriorityRuleEntity < Grape::Entity
    expose :id
    expose :group_id
    expose :kind
    expose :strength
    expose :project_id
    expose :required_unit_id
    expose :minimum_grade
  end
end
