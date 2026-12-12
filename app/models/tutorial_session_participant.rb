class TutorialSessionParticipant < ApplicationRecord
  belongs_to :tutorial_session
  belongs_to :user
  has_many :tutorial_queue_entries, dependent: :destroy
  has_many :tutorial_session_table_visits, dependent: :destroy

  enum :role, { student: 'student', tutor: 'tutor' }, validate: true

  validates :user_id, uniqueness: { scope: :tutorial_session_id }

  def current_table_visit
    tutorial_session_table_visits.current.first
  end

  def tutorial_session_table
    current_table_visit&.tutorial_session_table
  end

  def check_in_at_table!(table, checked_in_by: nil)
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
end
