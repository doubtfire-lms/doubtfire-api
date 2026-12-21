# frozen_string_literal: true

# Live reminders never enter the notification ledger or email digest.
class TutorialReminders
  def initialize(user, project: nil, now: Time.current)
    @user = user
    @project = project
    @now = now
    @refresh_at = now + 5.minutes
  end

  def response(read_keys: [])
    reminders = @project ? [] : staff_reminders
    reminders.concat(student_reminders)
    {
      reminders: reminders,
      unreadCount: @project ? 0 : reminders.count { |item| !read_keys.include?(item[:key]) },
      refreshAfterMs: ((@refresh_at - @now) * 1000).ceil
    }
  end

  private

  def staff_reminders
    return [] unless AuthorisationHelpers.authorise?(@user, User, :get_unit_roles)

    roles = UnitRole.where(user: @user, observer_only: [false, nil], role_id: [Role.tutor_id, Role.convenor_id])
    tutorials = TutorialTimetable.current_tutorials(@now)
                                 .joins(:unit_role).merge(roles)
                                 .where('unit_roles.unit_id = tutorials.unit_id')
                                 .preload(:unit, :campus, room: { building_floor: :building })
    tutorials.group_by(&:unit).flat_map do |unit, allocated|
      next [] unless AuthorisationHelpers.authorise?(@user, unit, :get_tutorial_timetable)

      allocated.filter_map { |tutorial| reminder(tutorial) }
    end
  end

  def student_reminders
    projects = if @project
                 Project.joins(:unit).where(id: @project.id, units: { active: true })
               else
                 Project.for_user(@user, false)
               end
    enrolments = TutorialEnrolment.joins(:tutorial, :project)
                                  .where(project_id: projects.select(:id))
                                  .where('projects.unit_id = tutorials.unit_id')
                                  .preload(tutorial: [:unit, :campus, { room: { building_floor: :building } }])
    enrolments.filter_map { |entry| reminder(entry.tutorial, entry.project_id) }
  end

  def reminder(tutorial, project_id = nil)
    schedule = TutorialTimetable::Schedule.new(tutorial, now: @now)
    return unless schedule.starts_at

    [schedule.tutor_accessible_from, schedule.starts_at, schedule.ends_at].each do |boundary|
      @refresh_at = boundary if boundary > @now && boundary < @refresh_at
    end
    return unless schedule.tutor_accessible?

    key = "#{tutorial.id}:#{schedule.starts_at.iso8601}"
    {
      key: project_id ? "project:#{project_id}:#{key}" : key,
      message: schedule.queue_open? ? 'Your tutorial is in progress' : 'Your tutorial is starting soon',
      destination: destination(project_id),
      tutorial: {
        id: tutorial.id,
        unitId: tutorial.unit_id,
        unitCode: tutorial.unit.code,
        projectId: project_id,
        abbreviation: tutorial.abbreviation,
        location: location(tutorial),
        startAt: schedule.starts_at.iso8601,
        endAt: schedule.ends_at.iso8601
      }.compact
    }
  end

  def destination(project_id)
    return { type: 'tutorial_session' } unless project_id

    { type: 'project_tutorials', path: "/projects/#{project_id}/tutorials" }
  end

  def location(tutorial)
    return tutorial.meeting_location unless tutorial.room

    room = Entities::RoomEntity.represent(tutorial.room, include_location_label: true)
    room.serializable_hash[:location_label].presence || tutorial.meeting_location
  end
end
