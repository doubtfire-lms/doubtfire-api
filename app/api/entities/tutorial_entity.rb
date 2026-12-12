module Entities
  class TutorialEntity < Grape::Entity
    expose :id
    expose :meeting_day
    expose :meeting_time
    expose :meeting_location
    expose :abbreviation
    expose :room_id
    expose :room do |tutorial|
      RoomEntity.represent(tutorial.room, include_location_label: true) if tutorial.room
    end
    expose :campus_id, expose_nil: false
    expose :capacity
    expose :duration_minutes
    expose :tutorial_stream_abbr, expose_nil: false do |tutorial, options|
      tutorial.tutorial_stream.abbreviation unless tutorial.tutorial_stream.nil?
    end
    # TODO: remove this and request it dynamically when needed
    expose :num_students do |tutorial, options|
      counts = options[:tutorial_student_counts]
      counts ? counts.fetch(tutorial.id, 0) : tutorial.num_students
    end
    expose :tutor_id, expose_nil: false do |tutorial, options|
      tutorial.tutor.id unless tutorial.tutor.nil?
    end
  end
end
