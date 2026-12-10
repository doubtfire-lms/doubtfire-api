class CreateLearningModulesAndModuleTasks < ActiveRecord::Migration[8.0]
  def change
    add_column :units, :learning_module, :boolean, default: false, null: false
    change_column_null :units, :last_teaching_date, true
    change_column_null :task_definitions, :start_date, true
    change_column_null :task_definitions, :target_date, true

    create_table :module_tasks do |t|
      t.bigint :user_id, null: false
      t.bigint :module_task_definition_id, null: false
      t.bigint :task_status_id, default: 1, null: false
      t.datetime :submission_date
      t.date :completion_date
      t.integer :quality_pts, default: -1, null: false

      t.timestamps
    end
    add_index :module_tasks, [:user_id, :module_task_definition_id], unique: true, name: 'idx_module_tasks_on_student_and_definition'
    add_index :module_tasks, :module_task_definition_id
    add_index :module_tasks, :task_status_id

    add_column :task_definitions, :module_task_definition_id, :bigint
    add_index :task_definitions, :module_task_definition_id
    add_index :task_definitions, [:unit_id, :module_task_definition_id], unique: true, name: 'idx_task_definitions_on_unit_and_module_definition'

    add_column :tasks, :module_task_id, :bigint
    add_index :tasks, [:module_task_id, :project_id], unique: true, name: 'idx_tasks_on_module_task_and_project'

    add_column :task_submissions, :module_task_id, :bigint
    add_column :task_submissions, :source_unit_id, :bigint
    add_index :task_submissions, [:module_task_id, :submission_time], name: 'idx_task_submissions_on_module_task_and_time'
    add_index :task_submissions, :source_unit_id

    change_column_null :submission_histories, :task_id, true
    add_column :submission_histories, :module_task_id, :bigint
    add_index :submission_histories, :module_task_id
    add_index :submission_histories, [:module_task_id, :submission_timestamp], unique: true, name: 'idx_module_submission_histories_on_task_and_time'

    change_column_null :task_comments, :task_id, true
    add_column :task_comments, :module_task_id, :bigint
    add_column :task_comments, :source_unit_id, :bigint
    add_index :task_comments, :module_task_id
    add_index :task_comments, :source_unit_id
  end
end
