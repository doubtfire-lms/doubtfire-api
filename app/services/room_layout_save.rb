class RoomLayoutSave
  class Invalid < StandardError; end
  class Conflict < StandardError; end

  def initialize(room, user, plan, upload)
    @room = room
    @user = user
    @plan = plan
    @upload = upload
  end

  def save!
    points = mask_points
    if @upload && @plan[:source] != 'image'
      raise Invalid, 'Select the room plan option to upload an image.'
    end

    RoomPlanImage.with_upload(@upload, 'room-layouts') do |file_key|
      old_key, layout = @room.building_floor.with_lock do
        @room.with_lock { save_layout!(file_key, points) }
      end
      RoomPlanImage.delete(old_key) if old_key != layout.image_file_key
      layout
    end
  end

  private

  def save_layout!(file_key, points)
    layout = @room.room_layouts.find_by(source: @plan[:source])
    unless [@plan[:id], @plan[:lock_version]] == [layout&.id, layout&.lock_version]
      raise Conflict, 'The room plan changed. Reopen the room before saving.'
    end

    layout ||= @room.room_layouts.build(created_by: @user)
    old_key = layout.image_file_key
    floor_source = @plan[:source] == 'floor'
    if floor_source && !@room.building_floor.floor_plan_layers.exists?
      raise Invalid, 'Upload a layer for this floor before using its plan.'
    end

    # Advance the revision even when the edit only changes child rows.
    layout.updated_at_will_change!
    layout.update!(@plan.slice(:rotation, :scale).merge(
                     source: @plan[:source], image_file_key: floor_source ? nil : file_key || old_key, updated_at: Time.current
                   ))
    layout.room_mask_points.destroy_all
    points.each_with_index { |point, position| layout.room_mask_points.create!(**point, position: position) }
    save_tables!(layout)
    @room.update!(active_room_layout: layout) if @room.active_room_layout_id != layout.id
    [old_key, layout.reload]
  end

  def mask_points
    points = Array(@plan[:mask_points]).map { |point| { x: point[:x].round(6), y: point[:y].round(6) } }
    return [] if @plan[:source] == 'image' || points.empty?

    twice_area = points.zip(points.rotate).sum { |a, b| (a[:x] * b[:y]) - (b[:x] * a[:y]) }
    return points if points.uniq.size >= 3 && !twice_area.zero?

    raise Invalid, 'Draw a room outline with at least three points and a nonzero area.'
  end

  def save_tables!(layout)
    tables = @plan[:tables]
    existing = layout.room_tables.index_by(&:id)
    ids = tables.filter_map { |table| table[:id] }
    unless ids.uniq == ids && (ids - existing.keys).empty?
      raise Invalid, 'Each saved table must belong to this room and appear only once.'
    end

    labels = tables.map { |table| table[:label].strip }
    raise Invalid, 'Each table number must be unique.' unless labels.uniq == labels

    (existing.keys - ids).each { |id| existing.fetch(id).destroy! }
    release_changed_labels!(existing, tables)
    tables.each do |attributes|
      table = existing[attributes[:id]] || layout.room_tables.build
      table.update!(attributes.slice(:label, :x, :y))
    end
  end

  def release_changed_labels!(existing, tables)
    # Release labels before updating, so two existing tables can exchange numbers.
    tables.each do |attributes|
      table = existing[attributes[:id]]
      table.update!(label: SecureRandom.uuid) if table && table.label != attributes[:label].strip
    end
  end
end
