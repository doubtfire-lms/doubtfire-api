module Entities
  class TutorialSessionParticipantEntity < Grape::Entity
    expose :id, :user_id, :role
    expose(:name) { |participant| participant.user.name }
    expose :personal_queue_open, if: ->(participant, _options) { participant.tutor? }
  end
end
