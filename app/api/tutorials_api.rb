require 'grape'

class TutorialsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers MimeCheckHelpers

  before do
    authenticated?
  end

  desc 'Get the weekly timetable for a unit in its current teaching period'
  params do
    requires :unit_id, type: Integer
    optional :week_start, type: Date, desc: 'Any date in the week to place the tutorials in'
  end
  get '/units/:unit_id/tutorials/timetable' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :get_tutorial_timetable
      error!({ error: 'Not authorised to view the tutorial timetable for this unit' }, 403)
    end

    timetable = TutorialTimetable.new(week_start: params[:week_start], unit: unit, viewer: current_user)
    present timetable.entries, with: Grape::Presenters::Presenter
  end

  desc 'Search a campus for active rooms to assign to a tutorial'
  params do
    requires :unit_id, :campus_id, type: Integer
    requires :query, type: String, allow_blank: false
  end
  get '/units/:unit_id/campuses/:campus_id/rooms' do
    unit = Unit.find(params[:unit_id])
    unless authorise? current_user, unit, :add_tutorial
      error!({ error: 'Not authorised to manage tutorials for this unit' }, 403)
    end

    query = params[:query].strip.first(255)
    rooms = Room.joins(building_floor: :building).where(rooms: { active: true }, buildings: { campus_id: params[:campus_id] })
    query.split(/[[:space:].·]+/).compact_blank.first(12).each do |term|
      rooms = rooms.where(
        'rooms.room_code LIKE :term OR rooms.name LIKE :term OR rooms.loc_code LIKE :term ' \
        'OR building_floors.code LIKE :term OR building_floors.display_name LIKE :term ' \
        'OR buildings.code LIKE :term OR buildings.full_name LIKE :term',
        term: "%#{Room.sanitize_sql_like(term)}%"
      )
    end

    exact_room_first = Arel.sql(
      "CASE WHEN CONCAT(buildings.code, '.', building_floors.code, '.', rooms.room_code) = ? " \
      'OR rooms.room_code = ? OR rooms.loc_code = ? THEN 0 ELSE 1 END',
      query.split('.').map(&:strip).join('.'), query, query
    )
    rooms = rooms.order(exact_room_first, 'buildings.code', 'building_floors.level', :room_code, :id)
                 .limit(20).preload(building_floor: :building)
    present rooms, with: Entities::RoomEntity, include_location_label: true
  end

  desc 'Update a tutorial'
  params do
    requires :id, type: Integer, desc: 'The user id to update'
    requires :tutorial, type: Hash do
      optional :abbreviation, type: String, desc: 'The tutorials code'
      optional :meeting_location, type: String,   desc: 'The tutorials location'
      optional :meeting_day, type: String, desc: 'Day of the tutorial'
      optional :tutor_id, type: Integer, desc: 'Id of the tutor'
      optional :campus_id, type: Integer, desc: 'Id of the campus'
      optional :room_id, type: Integer, desc: 'Id of the physical room'
      optional :capacity, type: Integer, desc: 'Capacity of the tutorial'
      optional :meeting_time, type: String, desc: 'Time of the tutorial'
      optional :duration_minutes, type: Integer, desc: 'Duration of the tutorial, in minutes'
    end
  end
  put '/tutorials/:id' do
    tutorial = Tutorial.find(params[:id])
    tut_params = params[:tutorial]
    # can only modify if current_user.id is same as :id provided
    # (i.e., user wants to update their own data) or if update_user token
    unless authorise? current_user, tutorial.unit, :add_tutorial
      error!({ error: "Cannot update tutorial with id=#{params[:id]} - not authorised" }, 403)
    end

    tutorial_parameters = ActionController::Parameters.new(params)
                                                      .require(:tutorial)
                                                      .permit(
                                                        :abbreviation,
                                                        :meeting_location,
                                                        :meeting_day,
                                                        :meeting_time,
                                                        :campus_id,
                                                        :capacity,
                                                        :duration_minutes
                                                      )

    if tutorial_parameters[:campus_id] == -1
      tutorial_parameters[:campus_id] = nil
    end

    Tutorial.transaction do
      tutorial.assign_tutor(User.find(tut_params[:tutor_id])) if tut_params[:tutor_id]
      if tut_params.key?(:room_id)
        tutorial_parameters[:room] = tut_params[:room_id] && Room.find(tut_params[:room_id])
      end
      tutorial.update!(tutorial_parameters)
    end
    present tutorial, with: Entities::TutorialEntity
  end

  desc 'Create tutorial'
  params do
    requires :tutorial, type: Hash do
      requires :unit_id,              type: Integer,  desc: 'Id of the unit'
      requires :tutor_id,             type: Integer,  desc: 'Id of the tutor'
      optional :campus_id,            type: Integer,  desc: 'Id of the campus', allow_blank: true
      optional :room_id,              type: Integer,  desc: 'Id of the physical room'
      requires :capacity,             type: Integer,  desc: 'Capacity of the tutorial',                       allow_blank: false
      requires :abbreviation,         type: String,   desc: 'The tutorials code',                             allow_blank: false
      requires :meeting_location,     type: String,   desc: 'The tutorials location',                         allow_blank: false
      requires :meeting_day,          type: String,   desc: 'Day of the tutorial',                            allow_blank: false
      requires :meeting_time,         type: String,   desc: 'Time of the tutorial',                           allow_blank: false
      requires :tutorial_stream_abbr, type: String,   desc: 'Abbreviation of the associated tutorial stream', allow_blank: false
      optional :duration_minutes,     type: Integer,  desc: 'Duration of the tutorial, in minutes (defaults to 120)', allow_blank: true
    end
  end
  post '/tutorials' do
    tut_params = params[:tutorial]
    unit = Unit.find(tut_params[:unit_id])

    unless authorise? current_user, unit, :add_tutorial
      error!({ error: 'Not authorised to create new tutorials' }, 403)
    end

    tutor = User.find(tut_params[:tutor_id])
    campus = tut_params[:campus_id].nil? || tut_params[:campus_id] == -1 ? nil : Campus.find(tut_params[:campus_id])

    # Set Tutorial Stream if available
    tutorial_stream_abbr = tut_params[:tutorial_stream_abbr]
    tutorial_stream = unit.tutorial_streams.find_by!(abbreviation: tutorial_stream_abbr) unless tutorial_stream_abbr.nil?

    unless tutorial_stream
      error!({ error: 'Tutorial must belong to a tutorial stream' }, 403)
    end

    room = Room.find(tut_params[:room_id]) if tut_params[:room_id]
    tutorial = unit.add_tutorial(tut_params[:meeting_day], tut_params[:meeting_time], tut_params[:meeting_location],
                                 tutor, campus, tut_params[:capacity], tut_params[:abbreviation], tutorial_stream, room: room)

    # Duration defaults to 120 minutes (2 hours) at the database level - only override it if the caller supplied one.
    tutorial&.update!(duration_minutes: tut_params[:duration_minutes]) if tut_params[:duration_minutes].present?

    present tutorial, with: Entities::TutorialEntity
  end

  desc 'Download CSV of all tutorials for the given unit'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to download tutorials from'
  end
  get '/units/:unit_id/tutorials/csv' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :download_unit_csv
      error!({ error: 'Not authorised to download CSV of tutorials' }, 403)
    end

    content_type 'application/octet-stream'
    header['Content-Disposition'] = "attachment; filename=#{unit.code}-Tutorials.csv"
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'
    env['api.format'] = :binary
    unit.tutorials_csv
  end

  desc 'Upload CSV of tutorials to the given unit'
  params do
    requires :unit_id, type: Integer, desc: 'The unit to upload tutorials to'
    requires :file, type: File, desc: 'CSV upload file.'
  end
  post '/units/:unit_id/tutorials/csv' do
    unit = Unit.find(params[:unit_id])

    unless authorise? current_user, unit, :upload_csv
      error!({ error: 'Not authorised to upload CSV of tutorials' }, 403)
    end

    if params[:file].blank?
      error!({ error: 'No file uploaded' }, 403)
    end

    # check mime is correct before uploading
    ensure_csv!(params[:file][:tempfile])

    present unit.import_tutorials_from_csv(params[:file][:tempfile]), with: Grape::Presenters::Presenter
  end

  desc 'Delete a tutorial'
  params do
    requires :id, type: Integer, desc: 'The tutorial id to delete'
  end
  delete '/tutorials/:id' do
    tutorial = Tutorial.find(params[:id])

    unless authorise? current_user, tutorial.unit, :add_tutorial
      error!({ error: 'Cannot delete tutorial - not authorised' }, 403)
    end

    begin
      tutorial.destroy!
    rescue ActiveRecord::DeleteRestrictionError, ActiveRecord::RecordNotDestroyed => e
      message = tutorial.errors.full_messages.to_sentence.presence || e.message
      error!({ error: message }, 422)
    end
    present true, with: Grape::Presenters::Presenter
  end
end
