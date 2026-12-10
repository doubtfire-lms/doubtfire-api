class CreateLearningModulesAndModuleTasks < ActiveRecord::Migration[8.0]
  def change
    add_column :units, :learning_module, :boolean, default: false, null: false
    change_column_null :units, :last_teaching_date, true
    change_column_null :task_definitions, :start_date, true
    change_column_null :task_definitions, :target_date, true

    add_column :task_definitions, :module_task_definition_id, :bigint
    add_index :task_definitions, :module_task_definition_id
    add_index :task_definitions, [:unit_id, :module_task_definition_id], unique: true, name: 'idx_task_definitions_on_unit_and_module_definition'

    add_column :tasks, :shared_task_id, :bigint
    add_index :tasks, [:shared_task_id, :project_id], unique: true

    add_column :task_submissions, :source_unit_id, :bigint
  end
end
