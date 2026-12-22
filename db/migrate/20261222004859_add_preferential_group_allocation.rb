class AddPreferentialGroupAllocation < ActiveRecord::Migration[8.0]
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

    # The tutorial stream whose tutorials are the meeting places and times for this set's groups
    add_reference :group_sets, :meeting_tutorial_stream, index: true

    # Give existing group sets a seed too
    reversible do |dir|
      dir.up { execute 'UPDATE group_sets SET allocation_seed = FLOOR(RAND() * 2147483647)' }
    end

    change_table :groups, bulk: true do |t|
      t.text    :description
      t.integer :max_meeting_slots, default: 1, null: false # Small companies meet at one time, larger ones at two or three
    end

    add_reference :task_definitions, :preference_group_set, index: true

    create_table :group_preferences do |t|
      t.references :group_set, null: false
      t.references :project, null: false
      t.references :group, null: false
      t.integer :kind, null: false, default: 0 # 0 preferred, 1 avoid
      t.integer :rank                          # 1..n when preferred, nil when avoid
      t.timestamps
    end
    add_index :group_preferences, [:group_set_id, :project_id, :group_id], unique: true, name: 'index_group_prefs_on_set_project_group'
    add_index :group_preferences, [:group_set_id, :project_id, :rank], unique: true, name: 'index_group_prefs_on_set_project_rank'

    create_table :group_priority_rules do |t|
      t.references :group, null: false
      t.integer :kind, null: false                 # 0 student, 1 unit_result
      t.integer :strength, null: false, default: 1 # 0 low, 1 medium, 2 high
      t.references :project                        # student rules
      t.references :required_unit                  # unit_result rules
      t.integer :minimum_grade                     # unit_result rules, nil means any result
      t.timestamps
    end

    # The meeting slots each group has. A slot belongs to at most one group in a set.
    create_table :group_meeting_slots do |t|
      t.references :group_set, null: false
      t.references :group, null: false
      t.references :tutorial, null: false
      t.timestamps
    end
    add_index :group_meeting_slots, [:group_set_id, :tutorial_id], unique: true, name: 'index_group_meeting_slots_on_set_and_tutorial'

    # Slots a group cannot meet in, such as times the company is unavailable or other campuses
    create_table :group_unavailable_slots do |t|
      t.references :group, null: false
      t.references :tutorial, null: false
      t.timestamps
    end
    add_index :group_unavailable_slots, [:group_id, :tutorial_id], unique: true, name: 'index_group_unavailable_slots_on_group_and_tutorial'

    # Students rank meeting times, not slots, so slots at the same time share a preference
    create_table :meeting_time_preferences do |t|
      t.references :group_set, null: false
      t.references :project, null: false
      t.string :meeting_day, null: false
      t.string :meeting_time, null: false
      t.integer :kind, null: false, default: 0 # 0 preferred, 1 avoid
      t.integer :rank                          # 1..n when preferred, nil when avoid
      t.timestamps
    end
    add_index :meeting_time_preferences, [:group_set_id, :project_id, :meeting_day, :meeting_time], unique: true, name: 'index_meeting_time_prefs_on_set_project_time'
    add_index :meeting_time_preferences, [:group_set_id, :project_id, :rank], unique: true, name: 'index_meeting_time_prefs_on_set_project_rank'
  end
end
