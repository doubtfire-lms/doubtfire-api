class AddMeetingSlotsToGroupSets < ActiveRecord::Migration[8.0]
  def change
    # The tutorial stream whose tutorials are the meeting places and times for this set's groups
    add_reference :group_sets, :meeting_tutorial_stream, index: true

    # Small companies meet at one time, larger ones at two or three
    add_column :groups, :max_meeting_slots, :integer, default: 1, null: false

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
