require 'grape'

class RoomLayoutsApi < Grape::API
  helpers AuthenticationHelpers

  before do
    authenticated?
    error!({ error: 'Only administrators can manage campus rooms.' }, 403) unless current_user.has_admin_capability?
  end

  helpers do
    def current_campus
      Campus.find(params[:campus_id])
    end

    def campus_rooms
      current_campus.rooms
    end

    def current_room
      campus_rooms.find(params[:room_id])
    end

    def current_layout
      RoomLayout.find_by!(room: current_room)
    end

    params :marker_position do
      requires :x, type: BigDecimal
      requires :y, type: BigDecimal
    end
  end

  namespace :campuses do
    route_param :campus_id, type: Integer do
      resource :rooms do
        desc 'List physical rooms on a campus'
        get do
          rooms = campus_rooms.preload(building_floor: :building).order('buildings.code', 'building_floors.code', :room_code)
          present rooms, with: Entities::RoomEntity
        end

        desc 'Register a room on a building level'
        params do
          requires :building, type: String, allow_blank: false
          requires :level, type: String, allow_blank: false
          requires :room_code, type: String, allow_blank: false
        end
        post do
          campus = current_campus
          room = campus.with_lock do
            building = campus.buildings.find_or_create_by!(code: params[:building].strip) do |record|
              record.full_name = record.code
            end
            floor = building.building_floors.find_or_create_by!(code: params[:level].strip) do |record|
              record.display_name = record.code
            end
            floor.rooms.create!(room_code: params[:room_code])
          end
          present room, with: Entities::RoomEntity
        rescue ActiveRecord::RecordNotUnique
          error!({ error: 'That room code already exists on this building level.' }, 409)
        end

        route_param :room_id, type: Integer do
          resource :layout do
            desc 'Open the room layout'
            get do
              present current_layout, with: Entities::RoomLayoutEntity
            end

            desc 'Create or update the geometry of the room layout'
            params { requires :geometry, type: Hash }
            put do
              room = current_room
              layout = room.with_lock do
                drawing = room.room_layout || room.build_room_layout(created_by: current_user)
                drawing.update!(geometry: params[:geometry])
                drawing
              end
              present layout, with: Entities::RoomLayoutEntity
            end

            resource :tables do
              desc 'Place a table on the room layout'
              params do
                use :marker_position
                optional :label, type: String, allow_blank: false
              end
              post do
                layout = current_layout
                table = layout.with_lock do
                  layout.room_tables.create!(label: params[:label] || layout.next_table_label, x: params[:x], y: params[:y])
                end
                present table, with: Entities::RoomTableEntity
              end

              route_param :table_id, type: Integer do
                desc 'Rename or reposition a table'
                params do
                  optional :label, type: String, allow_blank: false
                  optional :x, type: BigDecimal
                  optional :y, type: BigDecimal
                  at_least_one_of :label, :x, :y
                end
                patch do
                  layout = current_layout
                  table = layout.with_lock do
                    marker = layout.room_tables.find(params[:table_id])
                    marker.update!(declared(params, include_missing: false).slice(:label, :x, :y))
                    marker
                  end
                  present table, with: Entities::RoomTableEntity
                end

                desc 'Remove a table from a layout'
                delete do
                  layout = current_layout
                  layout.with_lock { layout.room_tables.find(params[:table_id]).destroy! }
                  status 204
                  body false
                end
              end
            end
          end
        end
      end
    end
  end
end
