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

  def self.allocation_changed(session, project)
    ActiveRecord.after_all_transactions_commit do
      ends_at = session.schedule.ends_at
      next unless ends_at&.future?

      # Cache only a change token. The current allocation always comes from the database.
      key = allocation_key(session.id, project.id)
      next unless Rails.cache.write(key, SecureRandom.uuid, expires_at: ends_at)

      NotificationChannel.broadcast_tutorial_reminders_changed(project.user_id)
    rescue StandardError => e
      Rails.logger.warn("Could not publish tutorial allocation change: #{e.class}")
    end
  end

  def self.allocation_key(session_id, project_id)
    "tutorial_allocation_change:#{session_id}:#{project_id}"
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
    item = {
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
    add_student_state(item, tutorial, schedule, project_id) if project_id && !@project
    item
  end

  def add_student_state(item, tutorial, schedule, project_id)
    session = TutorialSession.current_for(tutorial, schedule: schedule)
    return unless session

    item[:checkedIn] = true if session.tutorial_session_participants.checked_in_students.exists?(user_id: @user.id)
    token = allocation_token(session.id, project_id)
    return unless token

    allocation = session.tutorial_session_table_allocations.find_by(project_id: project_id)
    item[:key] = "#{item[:key]}:allocation:#{token}"
    item[:allocationChange] = { id: token, tableLabel: allocation&.tutorial_session_table&.label }
  end

  def allocation_token(session_id, project_id)
    Rails.cache.read(self.class.allocation_key(session_id, project_id))
  rescue StandardError => e
    Rails.logger.warn("Could not read tutorial allocation change: #{e.class}")
    nil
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
