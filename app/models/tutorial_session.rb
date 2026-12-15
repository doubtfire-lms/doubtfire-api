class TutorialSession < ApplicationRecord
  class OutsideScheduledWindow < StandardError; end
  class UnauthorizedTutor < StandardError; end

  belongs_to :tutorial
  belongs_to :room, optional: true
  belongs_to :room_layout, optional: true

  has_many :tutorial_session_participants, dependent: :destroy
  has_many :tutorial_session_tables, dependent: :destroy
  has_many :tutorial_queue_entries, dependent: :destroy

  validates :week_start_on, :opened_at, presence: true
  validate :layout_belongs_to_room
  after_create :copy_room_tables
  after_create_commit :schedule_finalization

  def self.current_for(tutorial)
    find_by(tutorial: tutorial, week_start_on: TutorialTimetable::Schedule.new(tutorial).week_start_on)
  end

  # Entering the room creates the weekly session and first attendance visit together.
  def self.start!(tutorial:, user:)
    raise UnauthorizedTutor, 'Only unit tutors and convenors can enter' unless tutorial.unit.staff.exists?(user: user)

    schedule = TutorialTimetable::Schedule.new(tutorial)
    raise OutsideScheduledWindow unless schedule.tutor_accessible?

    transaction do
      session = create_or_find_by!(tutorial: tutorial, week_start_on: schedule.week_start_on) do |record|
        record.room = tutorial.room
        record.room_layout = record.room&.active_room_layout
        record.opened_at = Time.current
      end

      session.with_lock do
        raise OutsideScheduledWindow unless session.tutor_accessible?

        participant = session.tutorial_session_participants.find_or_create_by!(user: user) { |record| record.role = :tutor }
        raise UnauthorizedTutor, 'Already participating as a student' unless participant.tutor?

        participant.join!
      end
      session
    end
  end

  def schedule
    TutorialTimetable::Schedule.new(tutorial, week_start: week_start_on)
  end

  def tutor_accessible?
    !closed_at? && schedule.tutor_accessible?
  end

  def queue_open?
    !closed_at? && schedule.queue_open?
  end

  def leave!(user)
    with_lock do
      raise OutsideScheduledWindow unless tutor_accessible?

      participant = tutorial_session_participants.tutor.find_by(user: user)
      participant&.leave!
      participant
    end
  end

  # Internal scheduled closure. Return the revised deadline if the occurrence moved later.
  def close!(original_ends_at: nil)
    with_lock do
      next if closed_at?

      ends_at = schedule.ends_at || original_ends_at
      raise OutsideScheduledWindow, 'Tutorial has no scheduled end' unless ends_at

      next ends_at if Time.current < ends_at

      end_attendance_visits(ends_at)
      discard_room_snapshot
      tutorial_queue_entries.waiting.update_all(status: :cancelled, closed_at: ends_at, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      update!(closed_at: ends_at)
      nil
    end
  end

  private

  def schedule_finalization
    ends_at = schedule.ends_at
    FinalizeTutorialSessionJob.perform_at(ends_at, id, ends_at.iso8601) if ends_at
  end

  def end_attendance_visits(ends_at)
    visits = TutorialSessionParticipantVisit.current.where(tutorial_session_participant: tutorial_session_participants)
    # A timetable edit can move the deadline before an existing check-in.
    visits.update_all(['ended_at = GREATEST(started_at, ?), updated_at = ?', ends_at, Time.current]) # rubocop:disable Rails/SkipsModelValidations
  end

  def discard_room_snapshot
    TutorialSessionTableVisit.where(tutorial_session_table: tutorial_session_tables).delete_all
    tutorial_session_tables.delete_all
  end

  def layout_belongs_to_room
    return if room_layout.nil? || room_layout.room == room

    errors.add(:room_layout, 'must belong to the session room')
  end

  def copy_room_tables
    room_layout&.room_tables&.each do |table|
      tutorial_session_tables.create!(room_table: table, label: table.label, x: table.x, y: table.y)
    end
  end
end
