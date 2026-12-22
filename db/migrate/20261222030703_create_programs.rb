class CreatePrograms < ActiveRecord::Migration[8.0]
  def change
    create_table :program_definitions do |t|
      t.string :name, null: false
      t.timestamps
    end

    add_reference :units, :program_definition
    add_reference :units, :program

    create_table :program_sync_links do |t|
      t.references :program, null: false
      t.references :unit, null: false
      t.string :record_type, null: false
      t.bigint :source_id, null: false
      t.bigint :copy_id, null: false
      t.bigint :local_role_id
      t.boolean :local_observer
      t.index [:unit_id, :record_type, :source_id], unique: true, name: 'idx_program_source_per_unit'
      t.index [:record_type, :copy_id], unique: true
      t.index [:record_type, :source_id]
      t.timestamps
    end

    create_table :program_group_rules do |t|
      t.references :group_set, index: { unique: true }, null: false
      t.string :set_key, limit: 36, null: false
      t.json :group_keys, null: false
      t.references :initial_group
      t.references :advance_from
      t.references :advance_to
      t.timestamps
    end

    create_table :program_group_assignments do |t|
      t.references :program_definition, null: false
      t.references :program, null: false
      t.references :user, null: false
      t.string :set_key, limit: 36, null: false
      t.string :group_key, limit: 36
      t.index [:program_id, :user_id, :set_key], unique: true, name: 'idx_program_group_choice'
      t.index [:program_definition_id, :user_id, :set_key], name: 'idx_program_group_history'
      t.timestamps
    end
  end
end
