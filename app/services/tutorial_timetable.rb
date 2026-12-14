class TutorialTimetable
  def initialize(week_start:, unit: nil, viewer: nil)
    @now = Time.current
    @week_start = (week_start || @now.to_date).beginning_of_week
    @unit = unit
    @viewer = viewer
  end

  def entries
    tutorials = Tutorial.joins(unit: :teaching_period)
                        .where(units: { active: true })
                        .where('teaching_periods.start_date <= :now AND teaching_periods.end_date >= :now', now: @now)
                        .preload(:campus, unit: :teaching_period, unit_role: :user)
    tutorials = tutorials.where(unit_id: @unit.id) if @unit

    if @viewer
      tutorials = tutorials.preload(:tutorial_stream, room: { building_floor: :building })
      student_counts = TutorialEnrolment.joins(:project)
                                        .where(tutorial_id: tutorials.select(:id), projects: { enrolled: true })
                                        .group(:tutorial_id).count
    end

    tutorials.map { |tutorial| entry(tutorial, student_counts) }
  end

  private

  def entry(tutorial, student_counts)
    campus_timezone = tutorial.campus&.timezone.presence
    timezone = (ActiveSupport::TimeZone[campus_timezone] if campus_timezone) || Time.zone
    start_at = meeting_start(tutorial, timezone)
    end_at = start_at && (start_at + tutorial.duration_minutes.minutes)
    teaching_period = tutorial.unit.teaching_period
    data = {
      id: tutorial.id,
      unitId: tutorial.unit_id,
      unitCode: tutorial.unit.code,
      unitName: tutorial.unit.name,
      teachingPeriod: "#{teaching_period.period} #{teaching_period.year}",
      abbreviation: tutorial.abbreviation,
      meetingDay: tutorial.meeting_day,
      meetingTime: tutorial.meeting_time,
      meetingLocation: tutorial.meeting_location,
      durationMinutes: tutorial.duration_minutes,
      campus: tutorial.campus&.abbreviation,
      campusName: tutorial.campus&.name,
      timezone: timezone.tzinfo.name,
      tutorName: tutorial.tutor&.name,
      startAt: start_at&.iso8601,
      endAt: end_at&.iso8601
    }
    return data unless @viewer

    data.merge(
      tutorialStream: tutorial.tutorial_stream&.name,
      capacity: tutorial.capacity,
      numStudents: student_counts.fetch(tutorial.id, 0),
      room: tutorial.room && Entities::RoomEntity.represent(tutorial.room, include_location_label: true).serializable_hash,
      isAssignedToMe: tutorial.tutor&.id == @viewer.id,
      isActiveNow: start_at.present? && @now >= start_at && @now < end_at
    )
  end

  def meeting_start(tutorial, timezone)
    day = tutorial.meeting_day.to_s.strip[0, 3]
    weekday = Date::DAYNAMES.index { |name| name[0, 3].casecmp?(day) }
    return unless weekday && tutorial.meeting_time.present?

    timezone.parse("#{@week_start + ((weekday - 1) % 7)} #{tutorial.meeting_time}")
  rescue ArgumentError
    nil
  end
end
