require 'grape'

module Locations
  class BuildingFloorsApi < Grape::API
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers

    before do
      authenticated?
      unless authorise? current_user, User, :handle_campuses
        error!({ error: 'Only administrators can manage campus rooms.' }, 403)
      end
    end

    helpers do
      params :floor_details do
        requires :code, :display_name, type: String, allow_blank: false
        requires :level, type: Integer
      end
    end

    desc 'Add a floor to a building'
    params do
      requires :campus_id, :building_id, type: Integer
      use :floor_details
    end
    post '/campuses/:campus_id/buildings/:building_id/floors' do
      campus = Campus.find(params[:campus_id])
      building = campus.buildings.find(params[:building_id])
      floor = building.building_floors.create!(declared(params).except(:campus_id, :building_id))

      present floor, with: Entities::BuildingFloorEntity
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end

    desc 'Get a floor, its plan layers, and its rooms'
    params do
      requires :campus_id, :building_id, :floor_id, type: Integer
    end
    get '/campuses/:campus_id/buildings/:building_id/floors/:floor_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])

      present floor, with: Entities::BuildingFloorEntity, include_contents: true
    end

    desc 'Update a floor'
    params do
      requires :campus_id, :building_id, :floor_id, type: Integer
      use :floor_details
    end
    put '/campuses/:campus_id/buildings/:building_id/floors/:floor_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      floor.update!(declared(params).except(:campus_id, :building_id, :floor_id))

      present floor, with: Entities::BuildingFloorEntity
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end

    desc 'Delete a floor and its plan layers'
    params do
      requires :campus_id, :building_id, :floor_id, type: Integer
    end
    delete '/campuses/:campus_id/buildings/:building_id/floors/:floor_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      floor.with_lock { floor.destroy! }

      status 204
      body false
    rescue ActiveRecord::DeleteRestrictionError
      error!({ error: 'Remove the rooms on this floor before deleting it.' }, 409)
    end
  end
end
