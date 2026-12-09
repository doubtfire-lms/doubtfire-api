class CreateLearningModulesAndModuleTasks < ActiveRecord::Migration[8.0]
  def change
    create_table :learning_modules do |t|
      t.string :name, null: false
      t.string :description, limit: 4096

      t.timestamps
    end
    add_index :learning_modules, :name, unique: true

    create_table :module_task_definitions do |t|
      t.bigint :learning_module_id, null: false
      t.string :name, null: false
      t.string :abbreviation, null: false
      t.string :description, limit: 4096
      t.string :upload_requirements, limit: 4096
      t.boolean :restrict_status_updates, default: false, null: false
      t.boolean :staff_managed_task, default: false, null: false
      t.boolean :requires_discussion, default: false, null: false
      t.boolean :assess_in_portfolio_only, default: false, null: false
      t.integer :max_quality_pts, default: 0, null: false
      t.boolean :assessment_enabled, default: false, null: false
      t.bigint :overseer_image_id
      t.integer :plagiarism_warn_pct, default: 50, null: false
      t.string :similarity_language
      t.boolean :use_resources_for_jplag_base_code, default: false, null: false
      t.boolean :lock_assessments_to_tutorial_stream, default: false, null: false
      t.boolean :scorm_enabled, default: false, null: false
      t.boolean :scorm_allow_review, default: false, null: false
      t.boolean :scorm_bypass_test, default: false, null: false
      t.boolean :scorm_time_delay_enabled, default: false, null: false
      t.integer :scorm_attempt_limit, default: 0, null: false

      t.timestamps
    end
    add_index :module_task_definitions, :learning_module_id
    add_index :module_task_definitions, :overseer_image_id
    add_index :module_task_definitions, [:learning_module_id, :name], unique: true, name: 'idx_module_definitions_on_module_and_name'
    add_index :module_task_definitions, [:learning_module_id, :abbreviation], unique: true, name: 'idx_module_definitions_on_module_and_abbr'

    create_table :module_task_prerequisites do |t|
      t.bigint :module_task_definition_id, null: false
      t.bigint :prerequisite_id, null: false
      t.string :required_state, null: false

      t.timestamps
    end
    add_index :module_task_prerequisites, [:module_task_definition_id, :prerequisite_id], unique: true, name: 'idx_module_prerequisites_on_definition_and_prerequisite'
    add_index :module_task_prerequisites, :prerequisite_id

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

    change_column_null :overseer_steps, :task_definition_id, true
    add_column :overseer_steps, :module_task_definition_id, :bigint
    add_index :overseer_steps, :module_task_definition_id

    change_column_null :discussion_prompts, :task_definition_id, true
    add_column :discussion_prompts, :module_task_definition_id, :bigint
    add_index :discussion_prompts, :module_task_definition_id
  end
end
