require 'grape'

module Locations
  class BuildingsApi < Grape::API
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers

    before do
      authenticated?
      unless authorise? current_user, User, :handle_campuses
        error!({ error: 'Only administrators can manage campus rooms.' }, 403)
      end
    end

    helpers do
      params :building_details do
        requires :code, :full_name, type: String, allow_blank: false
        optional :address_line1, :address_line2, type: String
      end
    end

    desc 'List buildings on a campus'
    params do
      requires :campus_id, type: Integer
    end
    get '/campuses/:campus_id/buildings' do
      campus = Campus.find(params[:campus_id])

      present :campus_name, campus.name
      present :buildings, campus.buildings.order(:code), with: Entities::BuildingEntity
    end

    desc 'Add a building to a campus'
    params do
      requires :campus_id, type: Integer
      use :building_details
    end
    post '/campuses/:campus_id/buildings' do
      campus = Campus.find(params[:campus_id])
      details = declared(params, include_missing: false).except(:campus_id)
      building = campus.buildings.create!(details)

      present building, with: Entities::BuildingEntity
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end

    desc 'Get a building and its floors'
    params do
      requires :campus_id, :building_id, type: Integer
    end
    get '/campuses/:campus_id/buildings/:building_id' do
      campus = Campus.find(params[:campus_id])
      building = campus.buildings.find(params[:building_id])

      present building, with: Entities::BuildingEntity, include_floors: true
    end

    desc 'Update a building'
    params do
      requires :campus_id, :building_id, type: Integer
      use :building_details
    end
    put '/campuses/:campus_id/buildings/:building_id' do
      campus = Campus.find(params[:campus_id])
      building = campus.buildings.find(params[:building_id])
      details = declared(params, include_missing: false).except(:campus_id, :building_id)
      building.update!(details)

      present building, with: Entities::BuildingEntity
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end
  end
end
