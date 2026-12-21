class StudentTutorialSession
  class CheckInConflict < StandardError; end

  def initialize(project:, tutorial:)
    @project = project
    @tutorial = tutorial
    @schedule = TutorialTimetable::Schedule.new(tutorial)
    @session = TutorialSession.current_for(tutorial, schedule: @schedule)
  end

  def state
    return snapshot('ended') if schedule.ends_at && Time.current >= schedule.ends_at
    return snapshot('waiting') unless schedule.in_progress? && session&.started_at

    participant = session.tutorial_session_participants.find_by(user_id: project.user_id)
    table = participant.tutorial_session_table if participant&.student?
    snapshot(table ? 'checked_in' : 'ready', table, tutor: participant&.tutor?)
  end

  def check_in!(label)
    raise TutorialSession::OutsideScheduledWindow unless schedule.in_progress?
    raise CheckInConflict, 'Wait for your tutor to start the tutorial.' unless session

    session.with_lock(requires_new: true) do
      raise TutorialSession::OutsideScheduledWindow unless session.schedule.in_progress?
      raise CheckInConflict, 'Wait for your tutor to start the tutorial.' unless session.started_at

      session.enrolled_projects.lock.find_by!(id: project.id, user_id: project.user_id)
      table = session.table_for_label!(label)
      participant = student_participant!
      current = participant.current_table_visit
      if current && current.tutorial_session_table_id != table.id
        raise CheckInConflict, 'You are already checked in at another table.'
      end

      # Only a table visit is recorded here. Attendance requires separate tutor confirmation.
      participant.check_in_at_table!(table)
      snapshot('checked_in', table)
    end
  end

  private

  attr_reader :project, :tutorial, :session, :schedule

  def student_participant!
    participant = session.tutorial_session_participants.find_or_create_by!(user_id: project.user_id) do |record|
      record.role = :student
    end
    raise CheckInConflict, 'You are participating as a tutor.' unless participant.student?

    participant
  end

  def table_available?(allocated_table)
    return !allocated_table.access_closed? if allocated_table

    session.tutorial_session_tables.access_open.exists?
  end

  def snapshot(status, table = nil, tutor: false)
    if session && %w[ready checked_in].include?(status)
      allocation = session.tutorial_session_table_allocations.find_by(project: project)
      allocated_table = allocation&.tutorial_session_table
    end
    {
      tutorial_id: tutorial.id, session_id: session&.id, status: status,
      starts_at: schedule.starts_at&.iso8601, ends_at: schedule.ends_at&.iso8601,
      can_check_in: status == 'ready' && !tutor && table_available?(allocated_table),
      allocated_table: allocated_table&.slice(:id, :label),
      current_table: table&.slice(:id, :label),
      checked_in: status == 'checked_in'
    }
  end
end
