module Entities
  class TutorialSessionEntity < Grape::Entity
    expose :id, :tutorial_id, :room_id, :room_layout_id, :week_start_on, :opened_at, :started_at
    expose :starts_at, :ends_at, :tutor_accessible, :queue_open
    expose :tutorial_session_tables, as: :tables, using: TutorialSessionTableEntity
    expose :participants, using: TutorialSessionParticipantEntity

    delegate :starts_at, to: :schedule

    delegate :ends_at, to: :schedule

    def tutor_accessible
      schedule.tutor_accessible?
    end

    def queue_open
      object.queue_open?
    end

    def participants
      return [] unless schedule.tutor_accessible?

      object.tutorial_session_participants.joins(:tutorial_session_participant_visits)
            .merge(TutorialSessionParticipantVisit.current).preload(:user).order(:id)
    end

    private

    def schedule
      @schedule ||= object.schedule
    end
  end
end
