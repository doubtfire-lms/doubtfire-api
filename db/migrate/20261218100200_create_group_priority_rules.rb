class CreateGroupPriorityRules < ActiveRecord::Migration[8.0]
  def change
    create_table :group_priority_rules do |t|
      t.references :group, null: false
      t.integer :kind, null: false                 # 0 student, 1 unit_result
      t.integer :strength, null: false, default: 1 # 0 low, 1 medium, 2 high
      t.references :project                        # student rules
      t.references :required_unit                  # unit_result rules
      t.integer :minimum_grade                     # unit_result rules, nil means any result
      t.timestamps
    end
  end
end
