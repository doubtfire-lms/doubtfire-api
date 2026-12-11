class TutorialSessionTable < ApplicationRecord
  belongs_to :tutorial_session
  belongs_to :room_table, optional: true
  has_many :tutorial_session_table_visits, dependent: :restrict_with_exception

  enum :access, { open: 'open', assigned_only: 'assigned_only', closed: 'closed' }, prefix: true, validate: true

  normalizes :label, with: ->(label) { label.strip }
  validates :label, presence: true, length: { maximum: 255 }, uniqueness: { scope: :tutorial_session_id }
  validates :x, :y, numericality: { in: 0..1 }
end
