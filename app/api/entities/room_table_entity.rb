module Entities
  class RoomTableEntity < Grape::Entity
    expose :id, :label
    expose(:x) { |table| table.x.to_f }
    expose(:y) { |table| table.y.to_f }
  end
end
