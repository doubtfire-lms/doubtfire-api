# frozen_string_literal: true

class TaWorkloadReport
  def initialize(unit, timezone, monday = timezone.today.beginning_of_week(:monday))
    @unit = unit
    # Local Mondays can be 167 or 169 hours apart across a daylight saving change.
    @week = monday.in_time_zone(timezone)...(monday + 7).in_time_zone(timezone)
  end

  def cache_key
    # Share results between timezones only when both week boundaries match.
    "doubtfire:#{Rails.env}:ta_workload:v1:#{@unit.id}:#{@week.begin.to_i}:#{@week.end.to_i}"
  end

  def rows
    # A viewer outside the scheduled timezones still gets fresh current-week totals.
    ttl = @unit.active? && @week.cover?(Time.current) ? 15.minutes : 1.hour
    DashboardReports.cache.fetch(cache_key, expires_in: ttl, race_condition_ttl: 10.seconds) { calculate }
  end

  def refresh!
    # Keep the previous result available during a slow or failed refresh.
    return if DashboardReports.cache.write(cache_key, calculate, expires_in: 1.hour)

    raise "Could not cache TA workload for unit #{@unit.id}"
  end

  private

  def calculate
    tutors = @unit.unit_roles.where(role_id: Role.tutor_id, observer_only: [false, nil])
    sessions = @unit.marking_sessions.where(user_id: tutors.select(:user_id), start_time: @week, during_tutorial: [false, nil])

    # Truncate each session like MarkingSession#duration_minutes. Joining activities
    # before summing would count a session once for every action in it.
    minutes = sessions.group(:user_id).sum('TIMESTAMPDIFF(MINUTE, start_time, end_time)')
    students = sessions.joins(:session_activities).where(session_activities: { action: 'assessing' })
                       .group(:user_id).distinct.count('session_activities.project_id')
    minutes.map do |user_id, total|
      { user_id: user_id, minutes: total.to_i, students_marked: students.fetch(user_id, 0) }
    end
  end
end
