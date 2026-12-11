class CreateCampusBuildingsAndRoomLayouts < ActiveRecord::Migration[8.0]
  def change
    create_table :buildings do |t|
      t.references :campus, null: false, index: false
      t.string :code, null: false, limit: 100
      t.string :full_name, null: false
      t.string :address_line1
      t.string :address_line2

      t.timestamps
      t.index [:campus_id, :code], unique: true
    end

    create_table :building_floors do |t|
      t.references :building, null: false, index: false
      t.string :code, null: false, limit: 50
      t.string :display_name, null: false
      t.integer :level, null: false

      t.timestamps
      t.index [:building_id, :code], unique: true
    end

    create_table :floor_plan_layers do |t|
      t.references :building_floor, null: false, index: false
      t.string :name, null: false
      t.string :file_key, null: false
      t.integer :position, null: false
      t.integer :rotation, null: false, default: 0
      t.decimal :scale, precision: 5, scale: 3, null: false, default: 1
      t.decimal :offset_x, precision: 7, scale: 4, null: false, default: 0
      t.decimal :offset_y, precision: 7, scale: 4, null: false, default: 0
      t.decimal :opacity, precision: 4, scale: 3, null: false, default: 1

      t.timestamps
      t.index [:building_floor_id, :position], unique: true
      t.check_constraint 'position >= 0', name: 'floor_plan_layers_nonnegative_position'
    end

    create_table :rooms do |t|
      t.references :building_floor, null: false, index: false
      t.references :active_room_layout, index: false
      t.string :loc_code
      t.string :room_code, null: false

      t.timestamps
      t.index [:building_floor_id, :room_code], unique: true
    end

    create_table :room_layouts do |t|
      t.references :room, null: false, index: false
      t.references :created_by, null: false
      t.string :source, null: false
      t.string :image_file_key
      t.integer :rotation, null: false, default: 0
      t.decimal :scale, precision: 5, scale: 3, null: false, default: 1
      t.integer :lock_version, null: false, default: 0

      t.timestamps
      t.index [:room_id, :source], unique: true
    end

    create_table :room_mask_points do |t|
      t.references :room_layout, null: false, index: false
      t.integer :position, null: false
      t.decimal :x, precision: 7, scale: 6, null: false
      t.decimal :y, precision: 7, scale: 6, null: false

      t.timestamps
      t.index [:room_layout_id, :position], unique: true
      t.check_constraint 'x BETWEEN 0 AND 1 AND y BETWEEN 0 AND 1', name: 'room_mask_points_coordinates_in_bounds'
    end

    create_table :room_tables do |t|
      t.references :room_layout, null: false, index: false
      t.string :label, null: false
      t.decimal :x, precision: 7, scale: 6, null: false
      t.decimal :y, precision: 7, scale: 6, null: false

      t.timestamps
      t.index [:room_layout_id, :label], unique: true
      t.check_constraint 'x BETWEEN 0 AND 1 AND y BETWEEN 0 AND 1', name: 'room_tables_coordinates_in_bounds'
    end

    add_reference :tutorials, :room, null: true
  end
end
