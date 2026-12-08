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

  desc 'Open the floor plan containing a saved room mask'
  params do
    requires :campus_id, :room_id, type: Integer
  end
  get '/campuses/:campus_id/rooms/:room_id/floor_plan' do
    layout = current_layout
    plan_id = layout.geometry['plan_id']
    error!({ error: 'This room has no saved floor plan.' }, 404) if plan_id.blank?
    plan = FloorPlanSnapshot.new(layout.room.building_floor, plan_id)
    error!({ error: 'This floor plan has no saved layers.' }, 404) if plan.layers.empty?
    plan.document.merge(selectedRoomId: layout.geometry.fetch('id'), revision: plan.revision)
  end

  desc 'Download a protected floor drawing layer'
  params do
    requires :campus_id, :room_id, :layer_id, type: Integer
  end
  get '/campuses/:campus_id/rooms/:room_id/floor_plan/layers/:layer_id' do
    layout = current_layout
    layer = layout.room.building_floor.floor_plan_layers.find(params[:layer_id])
    plan_id = layout.geometry['plan_id']
    key = layer.file_key
    unless plan_id.present? && layer.alignment&.fetch('plan_id', nil) == plan_id &&
           key.match?(%r{\Afloor-plans/[0-9a-f-]{36}\.(?:png|jpg|svg|img)\z})
      error!({ error: 'Floor layer unavailable.' }, 404)
    end
    path = File.join(FileHelper.student_work_dir, key)
    error!({ error: 'Floor layer unavailable.' }, 404) unless File.file?(path)
    content_type RoomPlanImage::TYPES.fetch(File.extname(key).delete_prefix('.')) { MimeCheckHelpers.mime_type(path).split(';').first }
    header 'Content-Disposition', 'attachment'
    header 'Cache-Control', 'private, no-store'
    header 'Content-Security-Policy', "sandbox; default-src 'none'"
    header 'X-Content-Type-Options', 'nosniff'
    env['api.format'] = :binary
    sendfile path
  end

  desc 'Delete a saved room mask and its table assignments'
  params do
    requires :campus_id, type: Integer
    requires :building, :level, :plan_id, :mask_id, :revision, type: String, allow_blank: false
  end
  delete '/campuses/:campus_id/floor_plan/rooms/:mask_id' do
    campus = current_campus
    removed_keys = []
    revision = campus.with_lock do
      floor = campus.buildings.find_by!(code: params[:building]).building_floors.find_by!(code: params[:level])
      plan = FloorPlanSnapshot.new(floor, params[:plan_id])
      layout = plan.rooms.find { |item| item.geometry['id'] == params[:mask_id] }
      error!({ error: 'Room layout unavailable.' }, 404) unless layout
      error!({ error: 'The floor plan changed. Reopen it before deleting.' }, 409) unless plan.revision == params[:revision]

      layout.destroy!
      if plan.rooms.one?
        plan.layers.each do |layer|
          removed_keys << layer.file_key
          layer.destroy!
        end
        nil
      else
        FloorPlanSnapshot.new(floor, params[:plan_id]).revision
      end
    end
    removed_keys.each do |key|
      FileUtils.rm_f(File.join(FileHelper.student_work_dir, key)) if key.match?(%r{\Afloor-plans/[0-9a-f-]{36}\.(?:png|jpg|svg|img)\z})
    end
    { revision: revision }
  end

  desc 'Save a floor drawing and its room masks'
  params do
    requires :campus_id, type: Integer
    requires :plan, type: Hash, coerce_with: ->(value) { JSON.parse(value).with_indifferent_access } do
      requires :id, type: String, allow_blank: false
      requires :building, type: String, allow_blank: false
      requires :level, type: String, allow_blank: false
      optional :revision, type: String, allow_blank: false
      optional :fullName, type: String
      optional :addressLine1, type: String
      optional :addressLine2, type: String
      requires :layers, type: Array, allow_blank: false do
        requires :id, type: String, allow_blank: false
        requires :name, type: String, allow_blank: false
        requires :width, :height, :rotation, :scale, :offsetX, :offsetY, :opacity, type: Float
        requires :visible, type: Boolean
      end
      requires :rooms, type: Array, allow_blank: false do
        requires :id, :name, type: String, allow_blank: false
        optional :target_room_id, type: Integer
        requires :points, type: Array, allow_blank: false do
          requires :x, :y, type: Float
        end
        optional :tables, type: Array do
          requires :number, type: Integer
          optional :label, type: String
          requires :layerId, type: String
          requires :edges, type: Array[Integer], allow_blank: false
          requires :anchor, type: Hash do
            requires :x, :y, type: Float
          end
        end
      end
    end
    optional :uploads, type: Hash
  end
  put '/campuses/:campus_id/floor_plan' do
    plan = declared(params, include_missing: false)[:plan]
    { revision: FloorPlanSave.new(current_campus, current_user, plan, params[:uploads] || {}).save! }
  rescue FloorPlanSave::Stale => e
    error!({ error: e.message }, 409)
  rescue FloorPlanSave::Invalid => e
    error!({ error: e.message }, 400)
  rescue FloorPlanSave::Conflict, ActiveRecord::RecordNotUnique
    error!({ error: 'A different floor plan or room layout already exists at this location.' }, 409)
  end

  namespace :campuses do
    route_param :campus_id, type: Integer do
      desc 'List buildings and their floors for the selected campus'
      get :buildings do
        campus_buildings_with_floors
      end

      resource :rooms do
        desc 'List physical rooms on a campus'
        params do
          optional :image_only, type: Boolean
          optional :without_layout, type: Boolean
        end
        get do
          rooms = campus_rooms.preload(building_floor: :building).order('buildings.code', 'building_floors.code', :room_code)
          rooms = rooms_with_images(rooms) if params[:image_only]
          rooms = rooms.where.missing(:room_layout) if params[:without_layout]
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
