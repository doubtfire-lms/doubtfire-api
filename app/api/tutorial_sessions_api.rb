require 'grape'

class TutorialSessionsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers

  before do
    authenticated?
  end

  helpers do
    def authorise_session!(tutorial, permission)
      return if authorise?(current_user, tutorial.unit, permission)

      error!({ error: 'Not authorised to access this tutorial session.' }, 403)
    end

    def session_for(permission)
      session = TutorialSession.find(params[:id])
      authorise_session!(session.tutorial, permission)
      session
    end

    def outside_window!
      error!({ error: 'This tutorial is outside its scheduled access window.' }, 409)
    end
  end

  desc 'Get the current weekly tutorial session, or return 204 if it has not started'
  params do
    requires :id, type: Integer
  end
  get '/tutorials/:id/sessions/current' do
    tutorial = Tutorial.find(params[:id])
    authorise_session!(tutorial, :view_tutorial_session)
    session = TutorialSession.current_for(tutorial)
    if session
      present session, with: Entities::TutorialSessionEntity
    else
      status 204
      body false
    end
  end

  desc 'Start or join the current tutorial session as a tutor'
  params do
    requires :id, type: Integer
  end
  post '/tutorials/:id/sessions/current/join' do
    tutorial = Tutorial.find(params[:id])
    authorise_session!(tutorial, :join_tutorial_session)
    session = TutorialSession.start!(tutorial: tutorial, user: current_user)
    status 200
    present session, with: Entities::TutorialSessionEntity
  rescue TutorialSession::UnauthorizedTutor => e
    error!({ error: e.message }, 403)
  rescue TutorialSession::OutsideScheduledWindow
    outside_window!
  end

  desc 'Get the tutorial session, current participants and session tables'
  params do
    requires :id, type: Integer
  end
  get '/tutorial_sessions/:id' do
    present session_for(:view_tutorial_session), with: Entities::TutorialSessionEntity
  end

  desc 'Open or close your personal queue in a tutorial session'
  params do
    requires :id, type: Integer
    requires :personal_queue_open, type: Boolean, values: [true, false]
  end
  patch '/tutorial_sessions/:id/participation' do
    session = session_for(:manage_tutorial_session)
    participant = session.with_lock do
      outside_window! unless session.tutor_accessible?
      tutor = session.tutorial_session_participants.tutor.lock.find_by(user: current_user)
      error!({ error: 'Join the session before changing participation.' }, 409) unless tutor&.current_visit

      tutor.set_personal_queue_open!(params[:personal_queue_open])
      tutor
    end
    present participant, with: Entities::TutorialSessionParticipantEntity
  end

  desc 'Leave a tutorial session without ending it for other participants'
  params do
    requires :id, type: Integer
  end
  post '/tutorial_sessions/:id/leave' do
    session_for(:join_tutorial_session).leave!(current_user)
    status 204
    body false
  rescue TutorialSession::OutsideScheduledWindow
    outside_window!
  end
end
