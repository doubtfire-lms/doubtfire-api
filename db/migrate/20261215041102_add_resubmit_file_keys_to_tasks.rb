class AddResubmitFileKeysToTasks < ActiveRecord::Migration[8.0]
  def change
    add_column :tasks, :resubmit_file_keys, :text
  end
end
