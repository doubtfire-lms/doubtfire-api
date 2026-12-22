module Entities
  class GroupSetEntity < Grape::Entity
    expose :id
    expose :name
    expose :allow_students_to_create_groups
    expose :allow_students_to_manage_groups
    expose :keep_groups_in_same_class
    expose :capacity
    expose :locked
    expose :description
    expose :allocation_type
    expose :max_preferences
    expose :max_avoids
    expose :preferences_open_at
    expose :preferences_due_at
    expose :late_preference_days
    expose :allow_preferences_outside_tutorial
    expose :allocated_at
    expose :preference_status
    expose :meeting_tutorial_stream_id
  end
end
