class TutorialTimetable
  class Schedule
    TUTOR_EARLY_ACCESS = 15.minutes

    attr_reader :timezone, :week_start_on, :starts_at, :ends_at

    def initialize(tutorial, week_start: nil, now: Time.current)
      @now = now
      campus_timezone = tutorial.campus&.timezone.presence
      @timezone = (ActiveSupport::TimeZone[campus_timezone] if campus_timezone) || Time.zone
      @week_start_on = (week_start || now.in_time_zone(timezone).to_date).beginning_of_week(:monday)
      @starts_at = meeting_start(tutorial)
      @ends_at = starts_at + tutorial.duration_minutes.minutes if starts_at
    end

    def tutor_accessible_from
      starts_at - TUTOR_EARLY_ACCESS if starts_at
    end

    def tutor_accessible?
      starts_at.present? && @now >= tutor_accessible_from && @now < ends_at
    end

    def in_progress?
      starts_at.present? && @now >= starts_at && @now < ends_at
    end

    alias queue_open? in_progress?

    private

    def meeting_start(tutorial)
      day = tutorial.meeting_day.to_s.strip[0, 3]
      weekday = Date::DAYNAMES.index { |name| name[0, 3].casecmp?(day) }
      return unless weekday && tutorial.meeting_time.present?

      meeting_date = week_start_on + ((weekday - 1) % 7)
      timezone.parse("#{meeting_date} #{tutorial.meeting_time}")
    rescue ArgumentError
      nil
    end
  end

  def initialize(week_start:, unit: nil, viewer: nil, project: nil)
    @now = Time.current
    @week_start = week_start
    @project = project
    @unit = project&.unit || unit
    @viewer = viewer
  end

  def self.current_tutorials(now)
    Tutorial.joins(unit: :teaching_period)
            .where(units: { active: true })
            .where('teaching_periods.start_date <= :now AND teaching_periods.end_date >= :now', now: now)
  end

  def entries(include_breaks: false)
    tutorials = @project ? project_tutorials : self.class.current_tutorials(@now)
    tutorials = tutorials.where(unit_id: @unit.id) if @unit && !@project
    tutorials = tutorials.preload(:campus, unit: :teaching_period, unit_role: :user)
    tutorials = tutorials.preload(unit: { teaching_period: :breaks }) if include_breaks

    if @viewer
      tutorials = tutorials.preload(:tutorial_stream, room: { building_floor: :building })
      student_counts = TutorialEnrolment.joins(:project)
                                        .where(tutorial_id: tutorials.select(:id), projects: { enrolled: true })
                                        .group(:tutorial_id).count
    end

    tutorials.map { |tutorial| entry(tutorial, student_counts, include_breaks: include_breaks) }
  end

  private

  def project_tutorials
    @enrolled_ids = @project.tutorial_enrolments.pluck(:tutorial_id)
    tutorials = @unit.tutorials
    return tutorials unless @project.campus_id

    tutorials.where(campus_id: [nil, @project.campus_id])
             .or(tutorials.where(id: @enrolled_ids))
  end

  def entry(tutorial, student_counts, include_breaks:)
    schedule = Schedule.new(tutorial, week_start: @week_start, now: @now)
    teaching_period = tutorial.unit.teaching_period
    data = {
      id: tutorial.id,
      unitId: tutorial.unit_id,
      unitCode: tutorial.unit.code,
      unitName: tutorial.unit.name,
      teachingPeriod: teaching_period && "#{teaching_period.period} #{teaching_period.year}",
      abbreviation: tutorial.abbreviation,
      meetingDay: tutorial.meeting_day,
      meetingTime: tutorial.meeting_time,
      meetingLocation: tutorial.meeting_location,
      durationMinutes: tutorial.duration_minutes,
      campus: tutorial.campus&.abbreviation,
      campusName: tutorial.campus&.name,
      timezone: schedule.timezone.tzinfo.name,
      tutorName: tutorial.tutor&.name,
      startAt: schedule.starts_at&.iso8601,
      endAt: schedule.ends_at&.iso8601
    }
    data[:breakLabel] = break_label(teaching_period, tutorial.campus, schedule.starts_at) if include_breaks
    data[:isEnrolled] = @enrolled_ids.include?(tutorial.id) if @project
    return data unless @viewer

    data.merge(
      tutorialStream: tutorial.tutorial_stream&.name,
      capacity: tutorial.capacity,
      numStudents: student_counts.fetch(tutorial.id, 0),
      room: tutorial.room && Entities::RoomEntity.represent(tutorial.room, include_location_label: true).serializable_hash,
      isAssignedToMe: tutorial.tutor&.id == @viewer.id,
      tutorAccessibleFrom: schedule.tutor_accessible_from&.iso8601,
      isActiveNow: schedule.queue_open?
    )
  end

  def break_label(teaching_period, campus, starts_at)
    return unless teaching_period && starts_at

    meeting_date = starts_at.to_date
    teaching_break = teaching_period.breaks_for(campus).find do |candidate|
      (candidate.start_date.to_date...candidate.end_date.to_date).cover?(meeting_date)
    end
    teaching_break && (teaching_break.label.presence || 'Teaching period break')
  end
end
