class StudentTutorialSession
  class CheckInConflict < StandardError; end
  class InvalidTable < StandardError; end
  class UnknownTable < StandardError; end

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
    visit = participant.current_table_visit if participant&.student?
    snapshot(visit ? 'checked_in' : 'ready', visit, tutor: participant&.tutor?)
  end

  def check_in!(label, expected_table_id: :unspecified, expected_visit_id: nil)
    raise TutorialSession::OutsideScheduledWindow unless schedule.in_progress?
    raise CheckInConflict, 'Wait for your tutor to start the tutorial.' unless session

    session.with_lock(requires_new: true) do
      raise TutorialSession::OutsideScheduledWindow unless session.schedule.in_progress?
      raise CheckInConflict, 'Wait for your tutor to start the tutorial.' unless session.started_at

      session.enrolled_projects.lock.find_by!(id: project.id, user_id: project.user_id)
      table = table_for_label!(label)
      participant = student_participant!
      current = participant.current_table_visit
      if expected_visit_id && current&.id != expected_visit_id
        raise CheckInConflict, 'Your check-in has changed. Please check your current table.'
      end
      if current && !expected_visit_id && current.tutorial_session_table_id != table.id
        raise CheckInConflict, 'You are already checked in at another table.'
      end
      confirm_access!(table, expected_table_id) unless current&.tutorial_session_table_id == table.id

      # Only a table visit is recorded here. Attendance requires separate tutor confirmation.
      visit = participant.check_in_at_table!(table)
      snapshot('checked_in', visit)
    end
  end

  private

  attr_reader :project, :tutorial, :session, :schedule

  def table_for_label!(label)
    session.table_for_label!(label)
  rescue ActiveRecord::RecordNotFound
    raise UnknownTable, "We couldn't find that table. Check the label and try again."
  end

  def allocated_table
    session.tutorial_session_table_allocations.find_by(project: project)&.tutorial_session_table
  end

  def confirm_access!(table, expected_table_id)
    assigned = allocated_table
    if expected_table_id != :unspecified && expected_table_id != assigned&.id
      raise CheckInConflict, 'Your table allocation has been removed. Please confirm your table.' unless assigned

      raise CheckInConflict, 'Your table allocation has changed. Please confirm your new table.'
    end

    error = table.student_access_error(assigned)
    raise InvalidTable, error if error
  end

  def student_participant!
    participant = session.tutorial_session_participants.find_or_create_by!(user_id: project.user_id) do |record|
      record.role = :student
    end
    raise CheckInConflict, 'You are participating as a tutor.' unless participant.student?

    participant
  end

  def check_in_error(allocated_table, tutor)
    return 'You are participating as a tutor.' if tutor
    return allocated_table.student_access_error(allocated_table) if allocated_table

    'There are no tables available. Please speak to your tutor.' unless session.tutorial_session_tables.access_open.exists?
  end

  def snapshot(status, visit = nil, tutor: false)
    assigned = allocated_table if %w[ready checked_in].include?(status)
    error = check_in_error(assigned, tutor) if status == 'ready'
    result = {
      tutorial_id: tutorial.id, session_id: session&.id, status: status,
      starts_at: schedule.starts_at&.iso8601, ends_at: schedule.ends_at&.iso8601,
      can_check_in: status == 'ready' && error.nil?,
      can_change_table: visit.present? && assigned&.id != visit.tutorial_session_table_id,
      allocated_table: assigned&.slice(:id, :label),
      current_table: visit&.tutorial_session_table&.slice(:id, :label),
      current_visit_id: visit&.id,
      checked_in_at: visit&.started_at&.iso8601,
      checked_in: status == 'checked_in'
    }
    result[:check_in_error] = error if error
    result
  end
end
