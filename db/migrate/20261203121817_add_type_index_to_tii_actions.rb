class AddTypeIndexToTiiActions < ActiveRecord::Migration[8.0]
  def change
    # Finding the latest action of a type (e.g. TiiActionFetchEula.last) otherwise scans the table
    add_index :tii_actions, :type
  end
end
