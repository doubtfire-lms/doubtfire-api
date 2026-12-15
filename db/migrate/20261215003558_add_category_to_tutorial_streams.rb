class AddCategoryToTutorialStreams < ActiveRecord::Migration[8.0]
  def change
    add_column :tutorial_streams, :category, :integer, null: false, default: 0
  end
end
