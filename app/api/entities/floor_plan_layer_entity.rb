module Entities
  class FloorPlanLayerEntity < Grape::Entity
    expose :id, :name, :position, :rotation

    %i[scale offset_x offset_y opacity].each do |field|
      expose(field) { |layer| layer.public_send(field).to_f }
    end
  end
end
