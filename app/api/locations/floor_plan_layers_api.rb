require 'grape'

module Locations
  class FloorPlanLayersApi < Grape::API
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers
    helpers PlanImageHelpers

    finally { apply_plan_cache_control }

    before do
      authenticated?
      unless authorise? current_user, User, :handle_campuses
        error!({ error: 'Only administrators can manage campus rooms.' }, 403)
      end
    end

    desc 'Upload a floor plan layer'
    params do
      requires :campus_id, :building_id, :floor_id, type: Integer
      requires :name, type: String, allow_blank: false
      requires :image, type: File
    end
    post '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/layers' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      layer = floor.add_plan_layer!(name: params[:name], upload: params[:image][:tempfile])

      present layer, with: Entities::FloorPlanLayerEntity
    rescue RoomPlanImage::Invalid => e
      error!({ error: e.message }, 400)
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end

    desc 'Download a floor plan layer image'
    params do
      requires :campus_id, :building_id, :floor_id, :layer_id, type: Integer
    end
    get '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/layers/:layer_id/image' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      layer = floor.floor_plan_layers.find(params[:layer_id])

      send_plan_image(layer.file_key, revalidate: true)
    end

    desc 'Update a floor plan layer'
    params do
      requires :campus_id, :building_id, :floor_id, :layer_id, type: Integer
      requires :name, type: String, allow_blank: false
      requires :rotation, type: Integer
      requires :scale, :offset_x, :offset_y, :opacity, type: BigDecimal
    end
    put '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/layers/:layer_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      details = declared(params).slice(:name, :rotation, :scale, :offset_x, :offset_y, :opacity)
      layer = floor.with_lock do
        record = floor.floor_plan_layers.find(params[:layer_id])
        record.update!(details)
        record
      end

      present layer, with: Entities::FloorPlanLayerEntity
    end

    desc 'Delete a floor plan layer'
    params do
      requires :campus_id, :building_id, :floor_id, :layer_id, type: Integer
    end
    delete '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/layers/:layer_id' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      floor.remove_plan_layer!(params[:layer_id])

      status 204
      body false
    rescue BuildingFloor::PlanInUse => e
      error!({ error: e.message }, 409)
    end
  end
end
