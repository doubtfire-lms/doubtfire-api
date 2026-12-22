class AddPreferentialAllocationToGroupSets < ActiveRecord::Migration[8.0]
  def change
    change_table :group_sets, bulk: true do |t|
      t.integer  :allocation_type, default: 0, null: false
      t.text     :description
      t.integer  :max_preferences, default: 5
      t.integer  :max_avoids, default: 2, null: false
      t.datetime :preferences_open_at
      t.datetime :preferences_due_at
      t.integer  :late_preference_days, default: 7, null: false
      t.boolean  :allow_preferences_outside_tutorial, default: false, null: false
      t.datetime :allocated_at
      t.integer  :allocation_seed
    end

    add_column :groups, :description, :text
    add_reference :task_definitions, :preference_group_set, index: true

    # Give existing group sets a seed too
    reversible do |dir|
      dir.up { execute 'UPDATE group_sets SET allocation_seed = FLOOR(RAND() * 2147483647)' }
    end
  end
end
