class ProgramInbox
  def initialize(user, mine)
    @user = user
    @mine = mine
  end

  def list(children)
    children.flat_map { |child| rows(child) }
            .sort_by { |row| [row[:pinned] ? 0 : 1, row[:waiting_since].to_i, row[:id]] }
  end

  private

  def rows(unit)
    return [] if @mine && !unit.unit_role_for(@user)

    tasks = unit.tasks_as_hash(unit.tasks_for_task_inbox(@user, @mine)).uniq { |task| task[:id] }
    return [] if tasks.empty?

    projects = unit.projects.where(id: tasks.pluck(:project_id)).includes(:user, groups: :group_set).index_by(&:id)
    definitions = unit.task_definitions.index_by(&:id)
    sources = unit.program_sync_links.where(record_type: 'TaskDefinition').pluck(:copy_id, :source_id).to_h
    tasks.map do |task|
      student = projects.fetch(task[:project_id])
      definition = definitions.fetch(task[:task_definition_id])
      task.slice(:id, :project_id, :status, :waiting_since, :num_new_comments).merge(
        pinned: ActiveModel::Type::Boolean.new.cast(task[:pinned]),
        unit_id: unit.id, unit_code: unit.code, unit_name: unit.name,
        student_id: student.user_id, student_name: student.user.name,
        task_definition_id: definition.id, task_name: definition.name, abbreviation: definition.abbreviation,
        source_id: unit.program_definition_id? ? definition.id : sources[definition.id],
        groups: student.groups.map { |group| "#{group.group_set.name} · #{group.name}" }
      )
    end
  end
end
