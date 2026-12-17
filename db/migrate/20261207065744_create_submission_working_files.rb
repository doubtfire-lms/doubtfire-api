class CreateSubmissionWorkingFiles < ActiveRecord::Migration[8.0]
  def change
    # One row per file a student (or group) has uploaded for a task's upload requirement.
    # The files stay between submissions, so a resubmission starts from them.
    create_table :submission_working_files do |t|
      t.references :task_definition, null: false
      # Exactly one owner: the student's project, or the group for group tasks
      t.bigint :project_id
      t.bigint :group_id

      t.string :upload_requirement_key, null: false, limit: 64
      t.string :original_filename, null: false
      t.string :content_type
      t.bigint :byte_size, null: false

      # SHA-256 of the stored file, and of the file at the last submission
      t.string :sha256, null: false, limit: 64
      t.string :previous_sha256, limit: 64

      t.references :uploaded_by, null: true

      t.timestamps
    end

    # One file per upload requirement for each owner
    add_index :submission_working_files, [:project_id, :task_definition_id, :upload_requirement_key],
              unique: true, name: 'index_working_files_on_project_requirement'
    add_index :submission_working_files, [:group_id, :task_definition_id, :upload_requirement_key],
              unique: true, name: 'index_working_files_on_group_requirement'
  end
end
