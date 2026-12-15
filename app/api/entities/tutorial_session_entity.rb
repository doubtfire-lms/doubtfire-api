module Entities
  class TutorialSessionEntity < Grape::Entity
    expose :id, :tutorial_id, :room_id, :room_layout_id, :week_start_on, :opened_at
    expose(:starts_at) { schedule.starts_at }
    expose(:ends_at) { schedule.ends_at }
    expose(:tutor_accessible) { schedule.tutor_accessible? }
    expose(:queue_open) { schedule.queue_open? }
    expose :tutorial_session_tables, as: :tables, using: TutorialSessionTableEntity
    expose :participants, using: TutorialSessionParticipantEntity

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
