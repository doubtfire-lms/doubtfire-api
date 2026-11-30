require 'grape'

class RoomLayoutsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers

  before { authenticated? }

  helpers do
    def layout_unit!(permission)
      unit = Unit.find(params[:unit_id])
      error!({ error: 'Not authorised to access room layouts for this unit.' }, 403) unless authorise?(current_user, unit, permission)
      unit
    end

    params :marker_position do
      requires :x, type: BigDecimal
      requires :y, type: BigDecimal
    end
  end

  namespace :units do
    route_param :unit_id, type: Integer do
      resource :rooms do
        desc 'List physical rooms on a campus'
        params { requires :campus_id, type: Integer }
        get do
          layout_unit!(:view_room_layouts)
          present Campus.find(params[:campus_id]).rooms.order(:room_code), with: Entities::RoomEntity
        end

        desc 'Register a physical room on a campus'
        params do
          requires :campus_id, type: Integer
          requires :room_code, type: String, allow_blank: false
        end
        post do
          layout_unit!(:manage_room_layouts)
          room = Campus.find(params[:campus_id]).rooms.create!(room_code: params[:room_code])
          present room, with: Entities::RoomEntity
        rescue ActiveRecord::RecordNotUnique
          error!({ error: 'That room code already exists on this campus.' }, 409)
        end
      end

      resource :room_layouts do
        desc 'List layouts for a unit'
        get do
          unit = layout_unit!(:view_room_layouts)
          present unit.room_layouts.includes(:room).order(:name, :id), with: Entities::RoomLayoutEntity
        end

        desc 'Save a layout with its floor plan and table markers'
        params do
          requires :room_id, type: Integer
          requires :name, type: String, allow_blank: false
          requires :floor_plan, type: File
          optional :tables, type: Array do
            requires :label, type: String, allow_blank: false
            use :marker_position
          end
        end
        post do
          unit = layout_unit!(:manage_room_layouts)
          image = params[:floor_plan][:tempfile]
          extension = { 'image/jpeg' => 'jpg', 'image/png' => 'png' }[MimeCheckHelpers.mime_type(image.path).split(';').first]
          error!({ error: 'Choose a PNG or JPEG floor plan.' }, 400) unless extension

          attributes = declared(params, include_missing: false)
          layout = RoomLayout.create_with_plan!(unit: unit, room: Room.find(params[:room_id]), created_by: current_user,
                                                name: params[:name], image: image, extension: extension,
                                                tables: attributes.fetch(:tables, []))
          present layout, with: Entities::RoomLayoutEntity, detail: true
        end

        route_param :layout_id, type: Integer do
          desc 'Open a saved layout'
          get do
            layout = layout_unit!(:view_room_layouts).room_layouts.find(params[:layout_id])
            present layout, with: Entities::RoomLayoutEntity, detail: true
          end

          desc 'Download the floor plan for a layout'
          get :floor_plan do
            layout = layout_unit!(:view_room_layouts).room_layouts.find(params[:layout_id])
            error!({ error: 'Floor plan not found.' }, 404) unless File.file?(layout.floor_plan_path)
            content_type layout.floor_plan_key.end_with?('.png') ? 'image/png' : 'image/jpeg'
            env['api.format'] = :binary
            sendfile layout.floor_plan_path
          end

          resource :tables do
            desc 'Place a table on a saved layout'
            params do
              use :marker_position
              optional :label, type: String, allow_blank: false
            end
            post do
              layout = layout_unit!(:manage_room_layouts).room_layouts.find(params[:layout_id])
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
                layout = layout_unit!(:manage_room_layouts).room_layouts.find(params[:layout_id])
                table = layout.with_lock do
                  marker = layout.room_tables.find(params[:table_id])
                  marker.update!(declared(params, include_missing: false).slice(:label, :x, :y))
                  marker
                end
                present table, with: Entities::RoomTableEntity
              end

              desc 'Remove a table from a layout'
              delete do
                layout = layout_unit!(:manage_room_layouts).room_layouts.find(params[:layout_id])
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
