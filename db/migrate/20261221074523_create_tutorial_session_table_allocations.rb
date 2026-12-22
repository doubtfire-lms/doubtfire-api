class CreateTutorialSessionTableAllocations < ActiveRecord::Migration[8.0]
  def change
    create_table :tutorial_session_table_allocations do |t|
      t.references :tutorial_session, null: false, index: false
      t.references :tutorial_session_table, null: false
      t.references :project, null: false
      t.references :allocated_by, null: false

      t.timestamps
      t.index [:tutorial_session_id, :project_id], unique: true, name: 'index_table_allocations_on_session_and_project'
    end
  end
end
