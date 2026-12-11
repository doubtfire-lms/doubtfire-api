class TutorialQueueEntry < ApplicationRecord
  belongs_to :tutorial_session
  belongs_to :tutorial_session_participant
  belongs_to :tutor, class_name: 'User', optional: true
  belongs_to :claimed_by, class_name: 'User', optional: true
  belongs_to :queued_by, class_name: 'User'
  belongs_to :task, optional: true

  enum :status, {
    waiting: 'waiting', claimed: 'claimed', resolved: 'resolved', cancelled: 'cancelled'
  }, validate: true
  enum :source, { student: 'student', tutor: 'tutor' }, prefix: true, validate: true

  before_validation -> { self.queued_at ||= Time.current }, on: :create
  validates :queued_at, presence: true
  validate :participant_is_in_session
  validate :task_belongs_to_student

  scope :for_tutor, ->(tutor) { where(tutor_id: [nil, tutor.id]) }
  scope :in_queue_order, -> { order(:queued_at, :id) }

  def claim(tutor)
    return false unless tutorial_session.tutorial_session_participants.tutor.exists?(user: tutor)

    transition(self.class.waiting.for_tutor(tutor), status: :claimed, claimed_by_id: tutor.id, claimed_at: Time.current)
  end

  def release(tutor)
    transition(self.class.claimed.where(claimed_by: tutor), status: :waiting, claimed_by_id: nil, claimed_at: nil)
  end

  def resolve(tutor)
    transition(self.class.claimed.where(claimed_by: tutor), status: :resolved, closed_at: Time.current)
  end

  def cancel
    transition(self.class.where(status: [:waiting, :claimed]), status: :cancelled, closed_at: Time.current)
  end

  private

  def transition(scope, changes)
    # The previous status and claimant are checked in the same update as the transition.
    return false unless scope.where(id: id).update_all(**changes, updated_at: Time.current) == 1 # rubocop:disable Rails/SkipsModelValidations

    reload
    true
  end

  def participant_is_in_session
    participant = tutorial_session_participant
    return if participant.nil? || (participant.student? && participant.tutorial_session == tutorial_session)

    errors.add(:tutorial_session_participant, 'must be a student in the same tutorial session')
  end

  def task_belongs_to_student
    return if task.nil? || tutorial_session_participant.nil? || tutorial_session.nil?
    return if task.project.user_id == tutorial_session_participant.user_id && task.project.unit_id == tutorial_session.tutorial.unit_id

    errors.add(:task, 'must belong to the student in this tutorial unit')
  end
end
