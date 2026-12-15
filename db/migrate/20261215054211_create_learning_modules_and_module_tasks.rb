class CreateLearningModulesAndModuleTasks < ActiveRecord::Migration[8.0]
  def up
    add_column :units, :learning_module, :boolean, default: false, null: false
    change_column_null :units, :last_teaching_date, true
    change_column_null :task_definitions, :start_date, true
    change_column_null :task_definitions, :target_date, true

    add_column :task_definitions, :module_task_definition_id, :bigint
    add_index :task_definitions, :module_task_definition_id
    add_index :task_definitions, [:unit_id, :module_task_definition_id], unique: true, name: 'idx_task_definitions_on_unit_and_module_definition'

    add_column :tasks, :shared_task_id, :bigint
    add_column :tasks, :module_progress_frozen_at, :datetime
    add_index :tasks, [:shared_task_id, :project_id], unique: true

    add_column :task_submissions, :source_unit_id, :bigint
  end

  def down
    # Fill in legacy fields before MySQL commits any schema changes.
    connection.transaction { restore_teaching_settings }

    change_column_null :task_definitions, :target_date, false
    change_column_null :task_definitions, :start_date, false
    change_column_null :units, :last_teaching_date, false

    remove_column :task_submissions, :source_unit_id, if_exists: true
    remove_index :tasks, [:shared_task_id, :project_id], if_exists: true
    remove_column :tasks, :module_progress_frozen_at, if_exists: true
    remove_column :tasks, :shared_task_id, if_exists: true
    remove_index :task_definitions, name: 'idx_task_definitions_on_unit_and_module_definition', if_exists: true
    remove_index :task_definitions, :module_task_definition_id, if_exists: true
    remove_column :task_definitions, :module_task_definition_id, if_exists: true
    remove_column :units, :learning_module, if_exists: true
  end

  private

  def restore_teaching_settings
    latest_period = TeachingPeriod.order(start_date: :desc, id: :desc).first
    default_start = latest_period&.start_date || Time.current.beginning_of_day
    default_end = latest_period&.end_date || (default_start + 2.weeks)
    modules = column_exists?(:units, :learning_module) ? Unit.where(learning_module: true) : Unit.none

    Unit.where(last_teaching_date: nil).or(modules.where('start_date IS NULL OR end_date IS NULL'))
        .includes(:teaching_period).find_each do |unit|
      restore_unit_dates(unit, latest_period, default_start, default_end)
    end

    module_definitions = TaskDefinition.where(unit_id: modules.select(:id))
    if column_exists?(:task_definitions, :module_task_definition_id)
      module_definitions = module_definitions.or(TaskDefinition.where.not(module_task_definition_id: nil))
    end
    TaskDefinition.where('start_date IS NULL OR target_date IS NULL')
                  .or(module_definitions.where('weighting IS NULL OR target_grade IS NULL'))
                  .includes(unit: :tutorial_streams).find_each do |definition|
      restore_task_settings(definition, default_start, default_end)
    end
  end

  def restore_unit_dates(unit, latest_period, default_start, default_end)
    period = unit.teaching_period || (latest_period if unit.start_date.nil? && unit.end_date.nil?)
    start_date = unit.start_date || [period&.start_date || default_start, unit.end_date].compact.min
    end_date = unit.end_date || [period&.end_date || default_end, start_date].max
    last_teaching_date = unit.last_teaching_date || (period&.last_teaching_date || end_date.to_date).clamp(start_date.to_date, end_date.to_date)

    # Saving through the model would reject teaching dates on a module.
    unit.update_columns(start_date: start_date, end_date: end_date, last_teaching_date: last_teaching_date) # rubocop:disable Rails/SkipsModelValidations
  end

  def restore_task_settings(definition, default_start, default_end)
    unit = definition.unit
    start_date = definition.start_date || [unit&.start_date || default_start, definition.target_date].compact.min
    target_date = definition.target_date || [unit&.end_date || default_end, start_date].max

    # Match the defaults for importing module tasks into a teaching unit.
    # rubocop:disable Rails/SkipsModelValidations
    definition.update_columns(
      start_date: start_date,
      target_date: target_date,
      target_grade: definition.target_grade || unit&.grade_values&.first || 0,
      weighting: definition.weighting || 4,
      tutorial_stream_id: definition.tutorial_stream_id || unit&.tutorial_streams&.first&.id
    )
    # rubocop:enable Rails/SkipsModelValidations
  end
end
