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

    def campus_buildings_with_floors
      current_campus.buildings.order(:code).preload(:building_floors).map do |building|
        {
          code: building.code,
          full_name: building.full_name,
          address_line1: building.address_line1,
          address_line2: building.address_line2,
          floors: building.building_floors.sort_by(&:code).map do |floor|
            { code: floor.code, display_name: floor.display_name }
          end
        }
      end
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

    def ordered_rooms
      Room.joins(building_floor: :building).preload(building_floor: :building)
          .order('buildings.campus_id', 'buildings.code', 'building_floors.code', :room_code)
    end

    def rooms_with_images(rooms)
      rooms.joins(:room_layout).where("JSON_VALUE(room_layouts.geometry, '$.image_file_key') IS NOT NULL")
    end

    def update_room_details!(room, details)
      campus = Campus.find(details[:campus_id])
      building = campus.buildings.find_or_initialize_by(code: details[:building].strip)
      name = details[:building_name].strip
      if building.new_record? || building.id == room.building.id || building.full_name == building.code
        building.update!(full_name: name)
      elsif building.full_name != name
        error!({ error: "Use the saved building name: #{building.full_name}." }, 400)
      end

      floor = building.building_floors.find_or_create_by!(code: details[:level].strip) do |record|
        record.display_name = record.code
      end
      room.update!(building_floor: floor, room_code: details[:room_code])
    end

    def register_room!
      campus = current_campus
      stored_path = nil
      upload = params.dig(:image, :tempfile)
      building_name = params[:building_name]&.strip
      if upload
        error!({ error: 'Enter a building name.' }, 400) if building_name.blank?
        error!({ error: 'Room plans must be 10 MB or smaller.' }, 400) if upload.size > 10.megabytes
        extension = RoomPlanImage.upload_extension(upload.path)
        error!({ error: 'Choose a PNG, JPEG, or self-contained SVG with basic shapes and presentation attributes.' }, 400) unless extension
        file_key = File.join('room-layouts', "#{SecureRandom.uuid}.#{extension}")
      end
      room = campus.with_lock do
        building = campus.buildings.find_or_initialize_by(code: params[:building].strip)
        if building.new_record? || (building.full_name == building.code && building_name.present?)
          building.update!(full_name: building_name.presence || building.code)
        elsif building_name.present? && building.full_name != building_name
          error!({ error: 'Use the saved name for this building code.' }, 400)
        end
        floor = building.building_floors.find_or_create_by!(code: params[:level].strip) do |record|
          record.display_name = record.code
        end
        record = floor.rooms.find_or_initialize_by(room_code: params[:room_code].strip)
        if record.new_record?
          record.save!
        elsif !upload
          raise ActiveRecord::RecordNotUnique
        end

        if upload
          record.with_lock do
            raise ActiveRecord::RecordNotUnique if record.room_layout
            layout = record.create_room_layout!(created_by: current_user, geometry: { image_file_key: file_key })
            Array(params[:tables]).each do |marker|
              layout.room_tables.create!(marker.slice(:label, :x, :y))
            end
            stored_path = File.join(FileHelper.student_work_dir, file_key)
            FileUtils.mkdir_p(File.dirname(stored_path))
            FileUtils.copy_file(upload.path, stored_path)
          end
        end
        record
      end
      committed = true
      room
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'That room code already exists on this building level.' }, 409)
    ensure
      FileUtils.rm_f(stored_path) if stored_path && !committed
    end

    def save_image_room_tables!
      room = current_room
      room.with_lock do
        if room.campus.id != params[:campus_id]
          error!({ error: 'The room moved to another campus. Reopen it before editing again.' }, 409)
        end

        drawing = RoomLayout.find_by!(room: room)
        drawing.with_lock do
          error!({ error: 'This room has no saved image layout.' }, 404) if drawing.image_file_key.blank?

          existing = drawing.room_tables.index_by(&:id)
          if drawing.tables_revision != params[:tables_revision]
            error!({ error: 'The saved tables changed. Cancel and reopen the layout before editing again.' }, 409)
          end

          tables = declared(params, include_missing: false)[:tables]
          ids = tables.filter_map { |table| table[:id] }
          unless ids.uniq == ids && (ids - existing.keys).empty?
            error!({ error: 'Each existing table must belong to this layout and appear only once.' }, 400)
          end

          details = params[:room_details]
          update_room_details!(room, details) if details

          (existing.keys - ids).each { |id| existing.fetch(id).destroy! }
          release_changed_table_labels!(existing, tables)
          tables.each do |table|
            marker = existing[table[:id]] || drawing.room_tables.build
            marker.update!(table.slice(:label, :x, :y))
          end
          drawing.room_tables.reload
        end
        drawing
      end
    rescue ActiveRecord::RecordNotUnique
      error!({ error: 'The room code or a table label is already in use.' }, 400)
    end

    def release_changed_table_labels!(existing, tables)
      # Release the old labels first so two retained tables can swap labels.
      tables.each do |table|
        marker = existing[table[:id]]
        marker.update!(label: SecureRandom.uuid) if marker && marker.label != table[:label].strip
      end
    end

    params :marker_position do
      requires :x, type: BigDecimal
      requires :y, type: BigDecimal
    end
  end

  desc 'List rooms with saved image layouts across campuses'
  get '/rooms/image_layouts' do
    present rooms_with_images(ordered_rooms), with: Entities::RoomEntity
  end

  desc 'List rooms with saved floor masks or standalone images across campuses'
  get '/rooms/layouts' do
    layouts = ordered_rooms.joins(:room_layout)
    floor_mask = "JSON_VALUE(room_layouts.geometry, '$.mask_points[0].x') IS NOT NULL"
    rooms = layouts.where(floor_mask).or(rooms_with_images(ordered_rooms))
                   .select("rooms.*, CASE WHEN #{floor_mask} THEN 'floor' ELSE 'image' END AS layout_kind")
    present rooms, with: Entities::RoomEntity, include_layout_kind: true
  end

  namespace :campuses do
    route_param :campus_id, type: Integer do
      desc 'List buildings and their floors for the selected campus'
      get :buildings do
        campus_buildings_with_floors
      end

      resource :rooms do
        desc 'Validate a temporary room and layout'
        params do
          requires :building, type: String, allow_blank: false
          requires :level, type: String, allow_blank: false
          requires :room_code, type: String, allow_blank: false
          optional :mask_points, type: Array do
            requires :x, type: Float
            requires :y, type: Float
          end
          optional :tables, type: Array do
            requires :label, type: String
            use :marker_position
          end
        end
        post :preview do
          building = current_campus.buildings.find_or_initialize_by(code: params[:building].strip)
          building.full_name = building.code if building.new_record?
          building.validate!
          floor = building.building_floors.find_or_initialize_by(code: params[:level].strip)
          floor.display_name = floor.code if floor.new_record?
          floor.validate!
          room = floor.rooms.build(room_code: params[:room_code])
          room.validate!
          geometry = declared(params, include_missing: false).slice(:mask_points)
          layout = room.build_room_layout(created_by: current_user, geometry: geometry)
          layout.validate!
          markers = Array(params[:tables]).map do |attrs|
            marker = layout.room_tables.build(attrs.slice(:label, :x, :y))
            marker.validate!
            marker
          end
          labels = markers.map { |marker| marker.label.downcase }
          error!({ error: 'Table labels must be unique within a room.' }, 400) unless labels.uniq == labels

          status 200
          { building: building.code, level: floor.code, room_code: room.room_code, geometry: layout.geometry }
        end

        desc 'List physical rooms on a campus'
        params { optional :image_only, type: Boolean }
        get do
          rooms = campus_rooms.preload(building_floor: :building).order('buildings.code', 'building_floors.code', :room_code)
          rooms = rooms_with_images(rooms) if params[:image_only]
          present rooms, with: Entities::RoomEntity
        end

        desc 'Register a room on a building level'
        params do
          requires :building, type: String, allow_blank: false
          requires :level, type: String, allow_blank: false
          requires :room_code, type: String, allow_blank: false
          optional :image, type: File
          given :image do
            requires :building_name, type: String, allow_blank: false
            optional :tables, type: Array do
              requires :label, type: String, allow_blank: false
              use :marker_position
            end
          end
        end
        post do
          present register_room!, with: Entities::RoomEntity
        end

        route_param :room_id, type: Integer do
          resource :layout do
            desc 'Open the room layout'
            get do
              present current_layout, with: Entities::RoomLayoutEntity
            end

            desc 'Download the image attached to the room layout'
            get :image do
              key = current_layout.image_file_key.to_s
              match = RoomPlanImage::FILE_KEY.match(key)
              error!({ error: 'Room image unavailable.' }, 404) unless match
              path = File.join(FileHelper.student_work_dir, key)
              error!({ error: 'Room image unavailable.' }, 404) unless File.file?(path)

              content_type RoomPlanImage::TYPES.fetch(match[1])
              header 'Cache-Control', 'private, no-store'
              header 'Content-Security-Policy', "sandbox; default-src 'none'"
              header 'X-Content-Type-Options', 'nosniff'
              env['api.format'] = :binary
              sendfile path
            end

            desc 'Delete a saved image layout and its tables'
            params do
              requires :layout_id, type: Integer
              requires :tables_revision, type: String, allow_blank: false
            end
            delete do
              room = current_room
              key = room.with_lock do
                layout = RoomLayout.find_by!(room: room, id: params[:layout_id])
                layout.with_lock do
                  image_key = layout.image_file_key.to_s
                  error!({ error: 'This room has no saved image layout.' }, 404) if image_key.blank?
                  if layout.tables_revision != params[:tables_revision]
                    error!({ error: 'The saved tables changed. Reopen the layout before deleting it.' }, 409)
                  end

                  layout.destroy!
                  image_key
                end
              end
              if RoomPlanImage::FILE_KEY.match?(key)
                begin
                  File.delete(File.join(FileHelper.student_work_dir, key))
                rescue Errno::ENOENT
                  # The image was already absent.
                rescue SystemCallError => e
                  Rails.logger.warn("Unable to remove deleted room layout image: #{e.class}")
                end
              end
              status 204
              body false
            end

            desc 'Create or update the geometry of the room layout'
            params { requires :geometry, type: Hash }
            put do
              room = current_room
              layout = room.with_lock do
                drawing = room.room_layout || room.build_room_layout(created_by: current_user)
                key = params[:geometry]['image_file_key']
                error!({ error: 'Upload a room plan to set its file reference.' }, 400) if key && key != drawing.image_file_key
                drawing.update!(geometry: params[:geometry])
                drawing
              end
              present layout, with: Entities::RoomLayoutEntity
            end

            resource :tables do
              desc 'Save room details and tables for an existing image layout'
              params do
                requires :tables_revision, type: String, allow_blank: false
                optional :room_details, type: Hash do
                  requires :campus_id, type: Integer
                  requires :building, type: String, allow_blank: false
                  requires :building_name, type: String, allow_blank: false
                  requires :level, type: String, allow_blank: false
                  requires :room_code, type: String, allow_blank: false
                end
                requires :tables, type: Array do
                  optional :id, type: Integer
                  requires :label, type: String, allow_blank: false
                  use :marker_position
                end
              end
              put do
                present save_image_room_tables!, with: Entities::RoomLayoutEntity
              end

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
