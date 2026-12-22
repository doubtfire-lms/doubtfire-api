class TutorialSessionTableVisit < ApplicationRecord
  belongs_to :tutorial_session_participant
  belongs_to :tutorial_session_table
  belongs_to :checked_in_by, class_name: 'User', optional: true

  scope :current, -> { where(ended_at: nil) }

  validates :started_at, presence: true
  validates :ended_at, comparison: { greater_than_or_equal_to: :started_at }, allow_nil: true
  validate :table_belongs_to_session
  validate :table_is_accessible, on: :create

  def finish!(ended_at:)
    # End the visit only if another request has not already closed it.
    changed = self.class.current.where(id: id).update_all(ended_at: ended_at, updated_at: ended_at) # rubocop:disable Rails/SkipsModelValidations
    raise ActiveRecord::StaleObjectError.new(self, 'finish') if changed.zero?

    reload
  end

  private

  def table_is_accessible
    return unless tutorial_session_participant && tutorial_session_table
    return if errors[:tutorial_session_table].any?
    return if tutorial_session_table.lock!.accessible_to?(tutorial_session_participant)

    errors.add(:tutorial_session_table, 'is unavailable to this participant')
  end

  def table_belongs_to_session
    return unless tutorial_session_participant && tutorial_session_table
    return if tutorial_session_participant.tutorial_session_id == tutorial_session_table.tutorial_session_id

    errors.add(:tutorial_session_table, 'must belong to the same tutorial session')
  end
end
