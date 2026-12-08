# Rebuilds the saved floor plan for the editor and computes its revision.
class FloorPlanSnapshot
  attr_reader :floor, :plan_id

  def initialize(floor, plan_id)
    @floor = floor
    @plan_id = plan_id
  end

  def layers
    @layers ||= floor.floor_plan_layers.reload.select { |layer| layer.alignment&.fetch('plan_id', nil) == plan_id }
  end

  def rooms
    @rooms ||= RoomLayout.joins(:room).where(rooms: { building_floor_id: floor.id })
                         .where("JSON_VALUE(room_layouts.geometry, '$.plan_id') = ?", plan_id)
                         .includes(:room).order(:id).to_a
  end

  def document
    @document ||= {
      id: plan_id, campusId: floor.building.campus_id, campus: floor.building.campus.name,
      building: floor.building.code, fullName: floor.building.full_name, level: floor.code,
      addressLine1: floor.building.address_line1, addressLine2: floor.building.address_line2,
      layers: layers.map { |layer| layer.alignment.except('plan_id').merge(name: layer.name, layer_id: layer.id) },
      rooms: rooms.map do |layout|
        geometry = layout.geometry
        { id: geometry.fetch('id'), name: layout.room.room_code, points: geometry.fetch('mask_points'), tables: geometry.fetch('tables', []) }
      end
    }
  end

  def revision
    Digest::SHA256.hexdigest(document.to_json)
  end
end
