class CreateCampusRoomLayouts < ActiveRecord::Migration[8.0]
  def change
    create_table :rooms do |t|
      t.references :campus, null: false, foreign_key: true, index: false
      t.string :building, null: false, limit: 100
      t.string :level, null: false, limit: 50
      t.string :room_code, null: false

      t.timestamps
      t.index [:campus_id, :building, :level, :room_code], unique: true
    end

    create_table :room_layouts do |t|
      t.references :room, null: false, foreign_key: true, index: { unique: true }
      t.references :created_by, null: false, foreign_key: { to_table: :users }
      t.json :geometry, null: false

      t.timestamps
    end

    create_table :room_tables do |t|
      t.references :room_layout, null: false, foreign_key: true, index: false
      t.string :label, null: false
      t.decimal :x, precision: 7, scale: 6, null: false
      t.decimal :y, precision: 7, scale: 6, null: false

      t.timestamps
      t.index [:room_layout_id, :label], unique: true
      t.check_constraint 'x BETWEEN 0 AND 1 AND y BETWEEN 0 AND 1', name: 'room_tables_coordinates_in_bounds'
    end
  end
end
