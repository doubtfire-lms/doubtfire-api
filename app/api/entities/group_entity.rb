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
    expose :description
    expose :max_meeting_slots
    expose :meeting_tutorial_ids do |group, _options|
      group.group_meeting_slots.map(&:tutorial_id)
    end
    expose :unavailable_tutorial_ids do |group, _options|
      group.group_unavailable_slots.map(&:tutorial_id)
    end
  end
end
