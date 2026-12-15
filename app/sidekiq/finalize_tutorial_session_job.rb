# frozen_string_literal: true

class FinalizeTutorialSessionJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel'

  def perform(session_id, original_ends_at)
    session = TutorialSession.find_by(id: session_id)
    return unless session

    revised_ends_at = session.close!(original_ends_at: Time.iso8601(original_ends_at))
    self.class.perform_at(revised_ends_at, session_id, revised_ends_at.iso8601) if revised_ends_at
  end
end
