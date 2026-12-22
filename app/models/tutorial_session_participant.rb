class TutorialSessionParticipant < ApplicationRecord
  belongs_to :tutorial_session
  belongs_to :user
  has_many :tutorial_queue_entries, dependent: :destroy
  has_many :tutorial_session_participant_visits, dependent: :destroy
  has_many :tutorial_session_table_visits, dependent: :destroy

  enum :role, { student: 'student', tutor: 'tutor' }, validate: true

  validates :user_id, uniqueness: { scope: :tutorial_session_id }

  scope :checked_in_students, lambda {
    student.joins(:tutorial_session_table_visits).merge(TutorialSessionTableVisit.current)
  }

  def current_visit
    tutorial_session_participant_visits.current.first
  end

  def present_in_session?
    return current_table_visit.present? if student?

    tutorial_session.tutor_accessible? && current_visit.present?
  end

  # Count open visits only up to the scheduled tutorial end.
  def total_attendance_duration
    cutoff = [Time.current, tutorial_session.schedule.ends_at].compact.min
    tutorial_session_participant_visits.pluck(:started_at, :ended_at).sum do |started_at, ended_at|
      [(ended_at || cutoff) - started_at, 0].max
    end
  end

  def join!
    with_lock do
      current_visit || tutorial_session_participant_visits.create!(started_at: Time.current)
    end
  end

  def leave!
    with_lock do
      current_visit&.update!(ended_at: Time.current)
      if tutor?
        set_personal_queue_open!(false)
        return_entries_to_global_queue
      end
    end
  end

  def set_personal_queue_open!(open)
    update!(personal_queue_open: open)
  end

  def current_table_visit
    return unless tutorial_session.tutor_accessible?

    tutorial_session_table_visits.current.first
  end

  def tutorial_session_table
    current_table_visit&.tutorial_session_table
  end

  def check_in_at_table!(table, checked_in_by: nil)
    raise TutorialSession::OutsideScheduledWindow unless tutorial_session.tutor_accessible?

    transaction(requires_new: true) do
      visit = current_table_visit
      next visit if visit && visit.tutorial_session_table_id == table.id

      started_at = Time.current
      visit&.finish!(ended_at: started_at)
      tutorial_session_table_visits.create!(tutorial_session_table: table, checked_in_by: checked_in_by, started_at: started_at)
    end
  end

  def leave_table!
    current_table_visit&.finish!(ended_at: Time.current)
  end

  private

  def return_entries_to_global_queue
    entries = tutorial_session.tutorial_queue_entries
    # Move claims first so a claim released during departure is included in the waiting entries update.
    entries.claimed.where(claimed_by_id: user_id).update_all(status: :waiting, tutor_id: nil, claimed_by_id: nil, claimed_at: nil, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    entries.waiting.where(tutor_id: user_id).update_all(tutor_id: nil, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
  end
end
