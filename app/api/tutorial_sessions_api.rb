require 'grape'

class TutorialSessionsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers Locations::PlanImageHelpers

  finally { apply_plan_cache_control }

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

    def with_present_tutor(session)
      session.with_lock do
        outside_window! unless session.tutor_accessible?
        tutor = session.tutorial_session_participants.tutor.lock.find_by(user: current_user)
        error!({ error: 'Enter the room before performing this action.' }, 409) unless tutor&.current_visit

        yield tutor
      end
    end

    def allocation_project!(session, expected_table_id)
      project = session.enrolled_projects.find(params[:project_id])
      allocation = session.tutorial_session_table_allocations.find_by(project: project)
      if allocation&.tutorial_session_table_id != expected_table_id
        error!({ error: 'This allocation has changed. Check the updated table and try again.' }, 409)
      end
      project
    end

    def session_layout
      session = session_for(:view_tutorial_session)
      outside_window! unless session.tutor_accessible?
      tutor = session.tutorial_session_participants.tutor.find_by(user: current_user)
      error!({ error: 'Join the session to view its room plan.' }, 403) unless tutor&.current_visit

      session.room&.room_layouts&.find_by(id: session.room_layout_id) if session.room_layout_id
    end
  end

  desc 'Get the current weekly tutorial session, or return 204 if the room has not opened'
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

  desc 'Enter the current tutorial room as a tutor'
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

  desc 'Get the room plan referenced by the session, or return 204 if unavailable'
  params do
    requires :id, type: Integer
  end
  get '/tutorial_sessions/:id/layout' do
    layout = session_layout
    if layout
      present layout, with: Entities::RoomLayoutEntity, session_layout: true
    else
      status 204
      body false
    end
  end

  desc 'Download the session room image'
  params do
    requires :id, type: Integer
  end
  get '/tutorial_sessions/:id/layout/image' do
    layout = session_layout
    error!({ error: 'Plan image unavailable.' }, 404) unless layout&.source == 'image'

    send_plan_image(layout.image_file_key)
  end

  desc 'Download a layer of the session floor plan'
  params do
    requires :id, :layer_id, type: Integer
  end
  get '/tutorial_sessions/:id/layout/layers/:layer_id/image' do
    layout = session_layout
    error!({ error: 'Plan image unavailable.' }, 404) unless layout&.source == 'floor'

    layer = layout.room.building_floor.floor_plan_layers.find(params[:layer_id])
    send_plan_image(layer.file_key, revalidate: true)
  end

  desc 'List enrolled students, their allocations and current tables'
  params do
    requires :id, type: Integer
  end
  get '/tutorial_sessions/:id/allocations' do
    session = session_for(:manage_tutorial_session)
    with_present_tutor(session) do
      allocations = session.tutorial_session_table_allocations.pluck(:project_id, :tutorial_session_table_id).to_h
      visits = session.tutorial_session_participants.checked_in_students
                      .pluck(:user_id, :tutorial_session_table_id, 'tutorial_session_table_visits.id')
                      .index_by(&:first)
      session.enrolled_projects.preload(:user).order(:id).map do |project|
        _, table_id, visit_id = visits[project.user_id]
        {
          project_id: project.id, name: project.user.name, student_id: project.user.student_id,
          table_id: allocations[project.id], current_table_id: table_id, current_visit_id: visit_id
        }
      end
    end
  end

  desc 'Remove a student from the selected table without changing attendance'
  params do
    requires :id, :table_id, :project_id, type: Integer
    requires :allocated, type: Boolean
    optional :visit_id, type: Integer
  end
  delete '/tutorial_sessions/:id/tables/:table_id/students/:project_id' do
    session = session_for(:manage_tutorial_session)
    with_present_tutor(session) do
      table = session.tutorial_session_tables.find(params[:table_id])
      project = session.enrolled_projects.find(params[:project_id])
      session.remove_from_table!(project: project, table: table, removed_by: current_user,
                                 allocated: params[:allocated], visit_id: params[:visit_id])
    end
    status 204
    body false
  rescue TutorialSession::UnauthorizedTutor => e
    error!({ error: e.message }, 403)
  rescue TutorialSession::SeatChanged, ActiveRecord::StaleObjectError
    error!({ error: 'This seat has changed. Check the updated table and try again.' }, 409)
  end

  desc 'Change table access for new check-ins'
  params do
    requires :id, :table_id, type: Integer
    requires :access, :previous_access, type: String, values: TutorialSessionTable.accesses.keys
  end
  patch '/tutorial_sessions/:id/tables/:table_id' do
    session = session_for(:manage_tutorial_session)
    with_present_tutor(session) do
      table = session.tutorial_session_tables.find(params[:table_id])
      if table.access != params[:previous_access]
        error!({ error: 'Table access has changed. Check the updated access and try again.' }, 409)
      end

      table.update!(access: params[:access])
    end
    status 204
    body false
  end

  desc 'Allocate a student or move their allocation from the specified previous table'
  params do
    requires :id, :project_id, :table_id, type: Integer
    optional :previous_table_id, type: Integer
  end
  put '/tutorial_sessions/:id/allocations/:project_id' do
    session = session_for(:manage_tutorial_session)
    with_present_tutor(session) do
      project = allocation_project!(session, params[:previous_table_id])
      table = session.tutorial_session_tables.find(params[:table_id])
      session.allocate_table!(project: project, table: table, allocated_by: current_user)
    end
    status 204
    body false
  end

  desc 'Start the tutorial for everyone in the room'
  params do
    requires :id, type: Integer
  end
  post '/tutorial_sessions/:id/start' do
    session = session_for(:manage_tutorial_session)
    with_present_tutor(session) do
      session.update!(started_at: Time.current) unless session.started_at
    end
    status 200
    present session, with: Entities::TutorialSessionEntity
  end

  desc 'Open or close your personal queue in a tutorial session'
  params do
    requires :id, type: Integer
    requires :personal_queue_open, type: Boolean, values: [true, false]
  end
  patch '/tutorial_sessions/:id/participation' do
    session = session_for(:manage_tutorial_session)
    participant = with_present_tutor(session) do |tutor|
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
