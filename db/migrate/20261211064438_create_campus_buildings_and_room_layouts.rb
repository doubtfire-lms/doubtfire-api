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
      t.string :name
      t.boolean :active, null: false, default: true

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

    create_table :tutorial_sessions do |t|
      t.references :tutorial, null: false, index: false
      t.references :room
      t.references :room_layout
      t.date :week_start_on, null: false
      t.datetime :opened_at, null: false
      t.datetime :closed_at

      t.timestamps
      t.index [:tutorial_id, :week_start_on], unique: true
    end

    create_table :tutorial_session_tables do |t|
      t.references :tutorial_session, null: false, index: false
      t.references :room_table
      t.string :label, null: false
      t.decimal :x, precision: 7, scale: 6, null: false
      t.decimal :y, precision: 7, scale: 6, null: false
      t.string :access, null: false, limit: 13, default: 'open'

      t.timestamps
      t.index [:tutorial_session_id, :label], unique: true
      t.check_constraint 'x BETWEEN 0 AND 1 AND y BETWEEN 0 AND 1', name: 'tutorial_session_tables_coordinates_in_bounds'
    end

    create_table :tutorial_session_participants do |t|
      t.references :tutorial_session, null: false, index: false
      t.references :user, null: false
      t.string :role, null: false, limit: 7
      t.datetime :checked_in_at
      t.boolean :personal_queue_open, null: false, default: false

      t.timestamps
      t.index [:tutorial_session_id, :user_id], unique: true
    end

    create_table :tutorial_session_participant_visits do |t|
      t.references :tutorial_session_participant, null: false, index: false
      t.datetime :started_at, null: false
      t.datetime :ended_at
      t.bigint :active_participant_id, as: 'CASE WHEN ended_at IS NULL THEN tutorial_session_participant_id END', stored: true

      t.timestamps
      t.index :active_participant_id, unique: true
      t.index [:tutorial_session_participant_id, :started_at], name: 'index_tutorial_participant_visits_on_participant_and_start'
      t.check_constraint 'ended_at IS NULL OR ended_at >= started_at', name: 'tutorial_participant_visit_ends_after_start'
    end

    create_table :tutorial_session_table_visits do |t|
      t.references :tutorial_session_participant, null: false, index: false
      t.references :tutorial_session_table, null: false
      t.references :checked_in_by
      t.datetime :started_at, null: false
      t.datetime :ended_at
      t.bigint :active_participant_id, as: 'CASE WHEN ended_at IS NULL THEN tutorial_session_participant_id END', stored: true

      t.timestamps
      t.index :active_participant_id, unique: true
      t.index [:tutorial_session_participant_id, :started_at], name: 'index_tutorial_table_visits_on_participant_and_start'
      t.check_constraint 'ended_at IS NULL OR ended_at >= started_at', name: 'tutorial_table_visit_ends_after_start'
    end

    create_table :tutorial_queue_entries do |t|
      t.references :tutorial_session, null: false, index: false
      t.references :tutorial_session_participant, null: false
      t.references :tutor, index: false
      t.references :claimed_by
      t.references :queued_by, null: false
      t.references :task
      t.string :status, null: false, limit: 9, default: 'waiting'
      t.string :source, null: false, limit: 7, default: 'student'
      t.text :note
      t.datetime :queued_at, null: false
      t.datetime :claimed_at
      t.datetime :closed_at

      # Completed entries can share a participant. Only waiting and claimed entries reserve a slot.
      t.bigint :active_participant_id,
               as: "CASE WHEN status IN ('waiting', 'claimed') THEN tutorial_session_participant_id END",
               stored: true
      t.timestamps
      t.index :active_participant_id, unique: true
      t.index [:tutorial_session_id, :status, :tutor_id, :queued_at], name: 'index_tutorial_queue_entries_on_queue_order'
    end
  end
end
