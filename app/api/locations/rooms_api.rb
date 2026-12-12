require 'grape'

module Locations
  class RoomsApi < Grape::API
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers

    before do
      authenticated?
      unless authorise? current_user, User, :handle_campuses
        error!({ error: 'Only administrators can manage campus rooms.' }, 403)
      end
    end

    desc 'Add a room to a floor'
    params do
      requires :campus_id, :building_id, :floor_id, type: Integer
      requires :room_code, type: String, allow_blank: false
      optional :name, type: String
    end
    post '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/rooms' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      details = declared(params, include_missing: false).slice(:room_code, :name)
      room = floor.with_lock { floor.rooms.create!(details) }

      present room, with: Entities::RoomEntity
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end

    desc 'Get a room and its saved layout'
    params do
      requires :campus_id, :building_id, :floor_id, :room_id, type: Integer
    end
    get '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/rooms/:room_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      room = floor.rooms.find(params[:room_id])

      present room, with: Entities::RoomEntity, include_layout: true
    end

    desc 'Update a room code, name, or active status'
    params do
      requires :campus_id, :building_id, :floor_id, :room_id, type: Integer
      optional :room_code, type: String, allow_blank: false
      optional :name, type: String
      optional :active, type: Boolean
      at_least_one_of :room_code, :name, :active
    end
    put '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/rooms/:room_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      room = floor.rooms.find(params[:room_id])
      room.update!(declared(params, include_missing: false).slice(:room_code, :name, :active))

      present room, with: Entities::RoomEntity
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end

    desc 'Delete a room and its saved layout'
    params do
      requires :campus_id, :building_id, :floor_id, :room_id, type: Integer
    end
    delete '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/rooms/:room_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      floor.with_lock do
        floor.rooms.lock.find(params[:room_id]).destroy!
      end

      status 204
      body false
    rescue ActiveRecord::DeleteRestrictionError
      error!({ error: 'This room is assigned to a tutorial. Change the tutorial’s room before deleting it.' }, 409)
    end
  end
end
