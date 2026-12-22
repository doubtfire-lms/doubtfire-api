class CreateGroupPreferences < ActiveRecord::Migration[8.0]
  def change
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
  end
end
