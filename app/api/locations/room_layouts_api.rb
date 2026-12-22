require 'grape'

module Locations
  class RoomLayoutsApi < Grape::API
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

    helpers do
      params :coordinates do
        requires :x, :y, type: BigDecimal
      end
    end

    desc 'Download an uploaded room plan image'
    params do
      requires :campus_id, :building_id, :floor_id, :room_id, type: Integer
    end
    get '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/rooms/:room_id/layout/image' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      room = floor.rooms.find(params[:room_id])

      send_plan_image(room.room_layouts.find_by(source: 'image')&.image_file_key)
    end

    desc 'Save a room plan, outline, and tables'
    params do
      requires :campus_id, :building_id, :floor_id, :room_id, type: Integer
      requires :plan, type: Hash, coerce_with: ->(value) { JSON.parse(value) } do
        optional :id, :lock_version, type: Integer
        requires :source, type: String, values: %w[floor image]
        optional :rotation, type: Integer
        optional :scale, type: BigDecimal
        optional :mask_points, type: Array do
          use :coordinates
        end
        requires :tables, type: Array do
          optional :id, type: Integer
          requires :label, type: String, allow_blank: false
          use :coordinates
        end
      end
      optional :image, type: File
    end
    put '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/rooms/:room_id/layout' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      room = floor.rooms.find(params[:room_id])
      plan = declared(params, include_missing: false)[:plan]
      layout = RoomLayoutSave.new(room, current_user, plan, params.dig(:image, :tempfile)).save!

      present layout, with: Entities::RoomLayoutEntity
    rescue RoomPlanImage::Invalid, RoomLayoutSave::Invalid => e
      error!({ error: e.message }, 400)
    rescue RoomLayoutSave::Conflict => e
      error!({ error: e.message }, 409)
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That code or table number is already in use at this location.' }, 409)
    end

    desc 'Delete a room plan and its tables'
    params do
      requires :campus_id, :building_id, :floor_id, :room_id, :id, :lock_version, type: Integer
    end
    delete '/campuses/:campus_id/buildings/:building_id/floors/:floor_id/rooms/:room_id/layout' do
      building = Campus.find(params[:campus_id]).buildings.find(params[:building_id])
      floor = building.building_floors.find(params[:floor_id])
      room = floor.rooms.find(params[:room_id])
      room.with_lock do
        layout = room.room_layouts.find_by(id: params[:id])
        unless layout && layout.lock_version == params[:lock_version]
          error!({ error: 'The room plan changed. Reopen the room before removing it.' }, 409)
        end

        if room.active_room_layout_id == layout.id
          room.update!(active_room_layout: room.room_layouts.where.not(id: layout.id).first)
        end
        layout.destroy!
      end

      status 204
      body false
    end
  end
end
