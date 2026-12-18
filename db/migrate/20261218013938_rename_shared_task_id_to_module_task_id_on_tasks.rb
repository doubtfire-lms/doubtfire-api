class RenameSharedTaskIdToModuleTaskIdOnTasks < ActiveRecord::Migration[8.0]
  def change
    rename_column :tasks, :shared_task_id, :module_task_id
  end
end
