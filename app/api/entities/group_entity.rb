module Entities
  class GroupEntity < Grape::Entity
    expose :id
    expose :name
    expose :tutorial_id
    expose :group_set_id
    # TODO: remove this and request it dynamically when needed
    expose :student_count do |group, options|
      counts = options[:group_student_counts]
      counts ? counts.fetch(group.id, 0) : group.student_count
    end
    expose :capacity_adjustment
    expose :locked
  end
end
