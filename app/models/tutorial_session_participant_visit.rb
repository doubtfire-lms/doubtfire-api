class TutorialSessionParticipantVisit < ApplicationRecord
  belongs_to :tutorial_session_participant

  scope :current, -> { where(ended_at: nil) }

  validates :started_at, presence: true
  validates :ended_at, comparison: { greater_than_or_equal_to: :started_at }, allow_nil: true
end
