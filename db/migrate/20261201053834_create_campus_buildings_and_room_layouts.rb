class CreateCampusBuildingsAndRoomLayouts < ActiveRecord::Migration[8.0]
  def change
    create_table :buildings do |t|
      t.references :campus, null: false, foreign_key: true, index: false
      t.string :code, null: false, limit: 100
      t.string :full_name, null: false
      t.string :address_line_1
      t.string :address_line_2

      t.timestamps
      t.index [:campus_id, :code], unique: true
    end

    create_table :building_floors do |t|
      t.references :building, null: false, foreign_key: true, index: false
      t.string :code, null: false, limit: 50
      t.string :display_name, null: false

      t.timestamps
      t.index [:building_id, :code], unique: true
    end

    create_table :floor_plan_layers do |t|
      t.references :building_floor, null: false, foreign_key: true, index: false
      t.string :name, null: false
      t.string :file_key, null: false
      t.integer :position, null: false
      t.json :alignment

      t.timestamps
      t.index [:building_floor_id, :position], unique: true
      t.check_constraint 'position >= 0', name: 'floor_plan_layers_nonnegative_position'
    end

    create_table :rooms do |t|
      t.references :building_floor, null: false, foreign_key: true, index: false
      t.string :loc_code
      t.string :room_code, null: false

      t.timestamps
      t.index [:building_floor_id, :room_code], unique: true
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

    add_reference :tutorials, :room, null: true, foreign_key: true
  end
end
