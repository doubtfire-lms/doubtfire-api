# Validates and saves floor plan changes, including room masks and layer uploads.
class FloorPlanSave
  class Invalid < StandardError; end
  class Conflict < StandardError; end
  class Stale < StandardError; end

  def initialize(campus, user, plan, uploads)
    @campus = campus
    @user = user
    @plan = plan.with_indifferent_access
    @uploads = uploads
    @created_files = []
    @removed_files = []
  end

  def save!
    validate_ids!(@plan[:layers])
    validate_ids!(@plan[:rooms])
    revision = @campus.with_lock do
      building = @campus.buildings.find_or_initialize_by(code: @plan[:building].strip)
      building.full_name ||= building.code
      building.save! if building.new_record?
      @floor = building.building_floors.find_or_create_by!(code: @plan[:level].strip) do |floor|
        floor.display_name = floor.code
      end
      if @plan[:revision] && FloorPlanSnapshot.new(@floor, @plan[:id]).revision != @plan[:revision]
        raise Stale, 'This floor plan changed. Reopen the saved layout before updating it.'
      end
      building.full_name = @plan[:fullName].presence || building.full_name
      building.address_line1 = @plan[:addressLine1] if @plan.key?(:addressLine1)
      building.address_line2 = @plan[:addressLine2] if @plan.key?(:addressLine2)
      building.save!
      save_layers!
      save_rooms!
      FloorPlanSnapshot.new(@floor.reload, @plan[:id]).revision
    end
    committed = true
    revision
  ensure
    (committed ? @removed_files : @created_files).each { |path| FileUtils.rm_f(path) }
  end

  private

  def validate_ids!(items)
    ids = items.pluck(:id)
    raise Invalid, 'Each drawing item needs a unique ID.' unless ids.uniq == ids
  end

  def save_layers!
    layers = @floor.floor_plan_layers.to_a
    raise Conflict unless layers.all? { |layer| layer.alignment&.fetch('plan_id', nil) == @plan[:id] }

    existing = layers.index_by { |layer| layer.alignment['id'] }
    ids = @plan[:layers].pluck(:id)
    # Free the unique position slots before reordering or removing layers.
    if layers.any? && existing.keys != ids
      offset = layers.map(&:position).max + ids.size + 1
      layers.each { |layer| layer.update!(position: layer.position + offset) }
    end
    @svg_ids = []
    @plan[:layers].each_with_index do |attrs, position|
      layer = existing.delete(attrs[:id]) || @floor.floor_plan_layers.build
      layer.file_key = store_layer!(attrs[:id]) if layer.new_record?
      @svg_ids << attrs[:id] if File.extname(layer.file_key) == '.svg'
      alignment = attrs.except(:name).merge(plan_id: @plan[:id])
      layer.update!(name: attrs[:name], position: position, alignment: alignment)
    end
    raise Invalid, 'Upload at least one SVG layer.' if @svg_ids.empty?

    existing.each_value do |layer|
      @removed_files << File.join(FileHelper.student_work_dir, layer.file_key)
      layer.destroy!
    end
  end

  def store_layer!(id)
    upload = @uploads.dig(id, :tempfile)
    raise Invalid, 'A new floor layer is missing its file.' unless upload.respond_to?(:path)
    raise Invalid, 'Floor layers must be 10 MB or smaller.' if upload.size > 10.megabytes

    mime = MimeCheckHelpers.mime_type(upload.path).split(';').first
    extension = if %w[image/svg+xml application/xml text/xml text/plain].include?(mime)
                  # CAD exports commonly include a public SVG DTD. Never load it or expand entities.
                  xml = Nokogiri::XML(File.binread(upload.path)) { |config| config.strict.nonet }
                  raise Invalid, 'Choose a valid SVG floor layer.' unless xml.root&.name == 'svg' && xml.root.namespace&.href == 'http://www.w3.org/2000/svg'

                  'svg'
                elsif mime.start_with?('image/')
                  RoomPlanImage::TYPES.key(mime) || 'img'
                else
                  raise Invalid, 'Choose an image or SVG floor layer.'
                end
    key = File.join('floor-plans', "#{SecureRandom.uuid}.#{extension}")
    path = File.join(FileHelper.student_work_dir, key)
    @created_files << path
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.copy_file(upload.path, path)
    key
  rescue Nokogiri::XML::SyntaxError
    raise Invalid, 'Choose a valid SVG floor layer.'
  end

  def save_rooms!
    existing = FloorPlanSnapshot.new(@floor, @plan[:id]).rooms.index_by { |layout| layout.geometry['id'] }
    @plan[:rooms].each do |attrs|
      layout = existing.delete(attrs[:id])
      if attrs[:target_room_id]
        room = @floor.rooms.lock.find(attrs[:target_room_id])
        raise Invalid, 'The selected room already has a layout.' if room.room_layout && room.room_layout != layout
        raise Invalid, 'The selected room code changed. Reopen the floor plan.' unless room.room_code == attrs[:name]
      else
        room = layout&.room || @floor.rooms.find_or_initialize_by(room_code: attrs[:name].strip)
        raise Conflict if !layout && room.room_layout

        room.update!(room_code: attrs[:name])
      end
      layout ||= RoomLayout.new(created_by: @user)
      layout.room = room
      tables = attrs.fetch(:tables, [])
      unless tables.all? { |table| @svg_ids.include?(table[:layerId]) }
        raise Invalid, 'Each table must reference an SVG layer on this floor.'
      end
      geometry = { plan_id: @plan[:id], id: attrs[:id], mask_points: attrs[:points] }
      geometry[:tables] = tables if tables.any?
      layout.update!(geometry: geometry)
    end
    # Removing an outline leaves the registered room and its tutorial links intact.
    existing.each_value(&:destroy!)
  end
end
