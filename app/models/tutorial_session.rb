class TutorialSession < ApplicationRecord
  class OutsideScheduledWindow < StandardError; end
  class UnauthorizedTutor < StandardError; end
  class SeatChanged < StandardError; end

  belongs_to :tutorial
  belongs_to :room, optional: true
  belongs_to :room_layout, optional: true

  has_many :tutorial_session_participants, dependent: :destroy
  has_many :tutorial_session_table_allocations, dependent: :destroy
  has_many :tutorial_session_tables, dependent: :destroy
  has_many :tutorial_queue_entries, dependent: :destroy

  validates :week_start_on, :opened_at, presence: true
  validate :layout_belongs_to_room
  after_create :copy_room_tables

  def self.current_for(tutorial, schedule: TutorialTimetable::Schedule.new(tutorial))
    find_by(tutorial: tutorial, week_start_on: schedule.week_start_on)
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

  delegate :tutor_accessible?, to: :schedule

  def queue_open?
    started_at.present? && schedule.queue_open?
  end

  def table_for_label!(label)
    tutorial_session_tables.find_by!(label: label.to_s.strip)
  end

  def enrolled_projects
    tutorial.projects.where(unit_id: tutorial.unit_id, enrolled: true)
  end

  def allocate_table!(project:, table:, allocated_by:)
    with_lock do
      allocation = tutorial_session_table_allocations.find_or_initialize_by(project: project)
      notify = allocation.new_record? ? queue_open? : allocation.tutorial_session_table_id != table.id
      allocation.update!(tutorial_session_table: table, allocated_by: allocated_by)
      TutorialReminders.allocation_changed(self, project) if notify
      allocation
    end
  end

  def remove_from_table!(project:, table:, removed_by:, allocated:, visit_id: nil)
    unless tutorial.unit.staff.exists?(user: removed_by)
      raise UnauthorizedTutor, 'Only unit tutors and convenors can remove students from tables'
    end

    with_lock do
      allocation = tutorial_session_table_allocations.find_by(project: project, tutorial_session_table: table)
      student = tutorial_session_participants.student.find_by(user_id: project.user_id)
      visit = table.tutorial_session_table_visits.current.find_by(tutorial_session_participant: student) if student
      raise SeatChanged unless (allocation || visit) && allocation.present? == allocated && visit&.id == visit_id

      visit&.finish!(ended_at: Time.current)
      next unless allocation

      allocation.destroy!
      TutorialReminders.allocation_changed(self, project)
    end
  end

  def leave!(user)
    with_lock do
      raise OutsideScheduledWindow unless tutor_accessible?

      participant = tutorial_session_participants.tutor.find_by(user: user)
      participant&.leave!
      participant
    end
  end

  private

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
