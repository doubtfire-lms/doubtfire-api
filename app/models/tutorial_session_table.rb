class TutorialSessionTable < ApplicationRecord
  belongs_to :tutorial_session
  belongs_to :room_table, optional: true
  has_many :tutorial_session_table_allocations, dependent: :destroy
  has_many :tutorial_session_table_visits, dependent: :restrict_with_exception

  enum :access, { open: 'open', assigned_only: 'assigned_only', closed: 'closed' }, prefix: true, validate: true

  normalizes :label, with: ->(label) { label.strip }
  validates :label, presence: true, length: { maximum: 255 }, uniqueness: { scope: :tutorial_session_id }
  validates :x, :y, numericality: { in: 0..1 }

  def accessible_to?(participant)
    return false if access_closed? || participant.tutorial_session_id != tutorial_session_id
    return true if participant.tutor?

    project = tutorial_session.enrolled_projects.find_by(user_id: participant.user_id)
    return false unless project

    allocation = tutorial_session.tutorial_session_table_allocations.lock.find_by(project: project)
    allocation ? allocation.tutorial_session_table_id == id : access_open?
  end
end
