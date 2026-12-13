require 'grape'

class CompetenciesApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers MimeCheckHelpers

  before { authenticated? }

  helpers do
    params :claim_limits do
      optional :student_claim_cap, type: Integer, desc: 'First level students cannot claim'
      optional :student_skill_caps, type: Array do
        requires :skill_id, type: Integer
        requires :cap, type: Integer
      end
    end

    def require_competency_admin!
      error!({ error: 'Only administrators can manage competency curricula' }, 403) unless current_user.has_admin_capability?
    end

    def download_curriculum_csv(filename, data)
      content_type 'text/csv; charset=utf-8'
      header['Content-Disposition'] = "attachment; filename=#{filename.parameterize}.csv"
      header['Access-Control-Expose-Headers'] = 'Content-Disposition'
      env['api.format'] = :binary
      data
    end

    def import_curriculum_csv(importer)
      path = params[:file][:tempfile].path
      ensure_csv!(path, preserve_utf8: true)
      present importer.import(path), with: Grape::Presenters::Presenter
    end

    def require_unit_definition_editor!(unit)
      return if current_user.has_admin_capability? || authorise?(current_user, unit, :update)

      error!({ error: 'Not authorised to change the unit definition for this offering' }, 403)
    end

    def level_data(level)
      {
        id: level.id,
        skill_id: level.skill_id,
        name: level.name,
        rank: level.rank,
        description: level.description,
        official: level.official
      }
    end

    def skill_data(skill)
      {
        id: skill.id,
        code: skill.code,
        name: skill.name,
        description: skill.description,
        archived: skill.archived,
        levels: skill.skill_levels.sort_by(&:rank).map { |level| level_data(level) }
      }
    end

    def framework_data(framework)
      {
        id: framework.id,
        code: framework.code,
        name: framework.name,
        version: framework.version,
        description: framework.description,
        archived: framework.archived,
        skills: framework.skills.sort_by(&:code).map { |skill| skill_data(skill) }
      }
    end

    def save_catalog_record!(record, attributes)
      record.assign_attributes(attributes)
      error!({ error: record.errors.full_messages.to_sentence }, 422) unless record.save

      record
    end

    def requirement_data(requirement)
      level_details(requirement.skill_level)
    end

    def required_skills_data(requirements)
      requirements = requirements.preload(skill_level: :skill) unless requirements.loaded?
      requirements.map { |row| requirement_data(row) }
    end

    def level_details(level)
      level_data(level).merge(
        skill_code: level.skill.code,
        skill_name: level.skill.name,
        skill_description: level.skill.description,
        framework_id: level.skill.skill_framework_id
      )
    end

    # Count each task once per level, independently of its current task definition mappings.
    def user_evidence_counts(user)
      evidence = SkillEvidence.current.joins(task: :project).where(projects: { user_id: user.id, enrolled: true })
      if current_user != user && current_user.has_auditor_capability?
        evidence = evidence.where(projects: { unit_id: Unit.for_user_admin(current_user).select(:id) })
      end

      evidence.group('tasks.project_id', :skill_level_id)
              .pluck('tasks.project_id', :skill_level_id,
                     Arel.sql('COUNT(DISTINCT skill_evidences.task_id)'),
                     Arel.sql('COUNT(DISTINCT CASE WHEN endorsed_at IS NOT NULL THEN skill_evidences.task_id END)'))
    end

    def user_skill_units(user, counts)
      return [] if counts.empty?

      by_project = counts.group_by(&:first)
      projects = user.projects.where(id: by_project.keys, enrolled: true).includes(unit: :teaching_period)
      # A unit can be shared by several courses. Only label it with the student's own enrolments.
      courses = CourseUnitDefinition.joins(:course).where(course_id: user.courses.select(:id))
                                    .order('courses.code').pluck(:unit_definition_id, 'courses.code')
                                    .group_by(&:first)
      projects.sort_by { |project| [-project.unit.start_date.to_i, project.unit.code, project.id] }.map do |project|
        unit = project.unit
        {
          project_id: project.id,
          unit_id: unit.id,
          code: unit.code,
          name: unit.name,
          teaching_period: unit.teaching_period&.then { |period| "#{period.period} #{period.year}" } || unit.start_date.strftime('%b %Y'),
          course_codes: courses.fetch(unit.unit_definition_id, []).map(&:last).uniq,
          evidence: by_project.fetch(project.id).map do |_, level_id, submitted, endorsed|
            { skill_level_id: level_id, submitted: submitted, endorsed: endorsed }
          end
        }
      end
    end

    def claim_limits_data(record)
      {
        student_claim_cap: record.student_claim_cap,
        student_skill_caps: record.student_skill_caps.map { |entry| { skill_id: entry.skill_id, cap: entry.cap } }
      }
    end

    def student_skill_suggestions(unit, user_id)
      mapped = TaskDefinitionSkillMapping.where(task_definition: unit.task_definitions).distinct.pluck(:skill_id)
      definition = unit.unit_definition
      return { unit_skill_ids: mapped, course_skill_ids: [] } unless definition

      unit_skill_ids = mapped | definition.unit_definition_skill_requirements.pluck(:skill_id)
      enrolled = definition.courses.joins(:course_enrolments).where(course_enrolments: { user_id: user_id })
      course_skill_ids = CourseSkillRequirement.where(course: enrolled).distinct.pluck(:skill_id)
      { unit_skill_ids: unit_skill_ids, course_skill_ids: course_skill_ids - unit_skill_ids }
    end

    def replace_skill_caps!(record, rows)
      return if rows.nil?

      skill_ids = rows.map { |row| row[:skill_id] }
      if skill_ids.uniq.length != skill_ids.length || Skill.where(id: skill_ids).count != skill_ids.length
        record.errors.add(:student_skill_caps, 'must reference distinct existing skills')
        raise ActiveRecord::RecordInvalid, record
      end

      existing = record.student_skill_caps.index_by(&:skill_id)
      rows.each do |row|
        entry = existing.delete(row[:skill_id]) || record.student_skill_caps.build(skill_id: row[:skill_id])
        entry.update!(cap: row[:cap]) if entry.new_record? || entry.cap != row[:cap]
      end
      existing.each_value(&:destroy!)
    end

    def course_data(course)
      {
        **claim_limits_data(course),
        id: course.id,
        code: course.code,
        name: course.name,
        description: course.description,
        version: course.version,
        kind: course.kind,
        framework_ids: course.skill_framework_ids,
        unit_groups: course.course_unit_groups.map do |group|
          { id: group.id, name: group.name, min_units: group.min_units, position: group.position }
        end,
        units: course.course_unit_definitions.map do |row|
          { unit_definition_id: row.unit_definition_id, course_unit_group_id: row.course_unit_group_id }
        end,
        required_skills: required_skills_data(course.course_skill_requirements)
      }
    end

    def find_unit_group!(course, group_id)
      group = course.course_unit_groups.find_by(id: group_id)
      error!({ error: 'That unit group does not belong to this course' }, 422) unless group

      group
    end

    def unit_definition_data(definition)
      {
        **claim_limits_data(definition),
        id: definition.id,
        code: definition.code,
        name: definition.name,
        description: definition.description,
        version: definition.version,
        required_skills: required_skills_data(definition.unit_definition_skill_requirements)
      }
    end

    def unit_definition_assignment_data(unit)
      {
        unit_id: unit.id,
        unit_definition_id: unit.unit_definition_id,
        code: unit.code,
        name: unit.name,
        description: unit.description
      }
    end

    def replace_requirements!(owner, association_name, level_ids)
      levels = SkillLevel.includes(skill: :skill_framework).where(id: level_ids).index_by(&:id)
      error!({ error: 'An unknown skill level was selected' }, 422) unless levels.length == level_ids.uniq.length

      skills = level_ids.map { |id| levels.fetch(id).skill_id }
      error!({ error: 'Select at most one level per skill' }, 422) unless skills.uniq.length == skills.length

      if owner.is_a?(TaskDefinition)
        existing_level_ids = owner.task_definition_skill_mappings.pluck(:skill_level_id)
        archived_levels = levels.values.select do |level|
          (level.skill.archived || level.skill.skill_framework.archived) && !existing_level_ids.include?(level.id)
        end
        error!({ error: 'Archived framework skills cannot be added to tasks' }, 422) if archived_levels.any?
      end

      owner.public_send(association_name).delete_all
      level_ids.each do |id|
        level = levels.fetch(id)
        owner.public_send(association_name).create!(skill: level.skill, skill_level: level)
      end
    end
  end

  desc 'List skill frameworks and their skills'
  get '/skill_frameworks' do
    SkillFramework.includes(skills: :skill_levels).order(:code, :version).map { |framework| framework_data(framework) }
  end

  desc 'Download one framework version with its skills and levels'
  get '/skill_frameworks/:id/csv' do
    require_competency_admin!
    framework = SkillFramework.find(params[:id])
    download_curriculum_csv("#{framework.code}-#{framework.version}-skills", SkillFrameworkCsv.new(framework).export)
  end

  desc 'Import skills and levels for one framework version'
  params do
    requires :file, type: File
  end
  post '/skill_frameworks/:id/csv' do
    require_competency_admin!
    import_curriculum_csv(SkillFrameworkCsv.new(SkillFramework.find(params[:id])))
  end

  desc 'Create a skill framework version'
  params do
    requires :skill_framework, type: Hash do
      requires :code, type: String
      requires :name, type: String
      requires :version, type: String
      optional :description, type: String
      optional :archived, type: Boolean
    end
  end
  post '/skill_frameworks' do
    require_competency_admin!
    framework = save_catalog_record!(SkillFramework.new, params[:skill_framework].slice(:code, :name, :version, :description, :archived))
    framework_data(framework)
  end

  desc 'Update a skill framework version'
  params do
    requires :skill_framework, type: Hash do
      optional :code, type: String
      optional :name, type: String
      optional :version, type: String
      optional :description, type: String
      optional :archived, type: Boolean
    end
  end
  put '/skill_frameworks/:id' do
    require_competency_admin!
    framework = save_catalog_record!(SkillFramework.find(params[:id]), params[:skill_framework].slice(:code, :name, :version, :description, :archived))
    framework_data(framework)
  end

  desc 'Add a skill to a framework version'
  params do
    requires :skill, type: Hash do
      requires :code, type: String
      requires :name, type: String
      optional :description, type: String
      optional :archived, type: Boolean
    end
  end
  post '/skill_frameworks/:framework_id/skills' do
    require_competency_admin!
    framework = SkillFramework.find(params[:framework_id])
    skill = save_catalog_record!(framework.skills.build, params[:skill].slice(:code, :name, :description, :archived))
    skill_data(skill)
  end

  desc 'Update a skill'
  params do
    requires :skill, type: Hash do
      optional :code, type: String
      optional :name, type: String
      optional :description, type: String
      optional :archived, type: Boolean
    end
  end
  put '/skills/:id' do
    require_competency_admin!
    skill = save_catalog_record!(Skill.find(params[:id]), params[:skill].slice(:code, :name, :description, :archived))
    skill_data(skill)
  end

  desc 'Add a level to a skill'
  params do
    requires :skill_level, type: Hash do
      requires :name, type: String
      requires :rank, type: Integer
      optional :description, type: String
      optional :official, type: Boolean
    end
  end
  post '/skills/:skill_id/levels' do
    require_competency_admin!
    skill = Skill.find(params[:skill_id])
    level = save_catalog_record!(skill.skill_levels.build, params[:skill_level].slice(:name, :rank, :description, :official))
    level_data(level)
  end

  desc 'Update a skill level'
  params do
    requires :skill_level, type: Hash do
      optional :name, type: String
      optional :rank, type: Integer, desc: 'If provided, must match the current rank'
      optional :description, type: String
      optional :official, type: Boolean
    end
  end
  put '/skill_levels/:id' do
    require_competency_admin!
    level = save_catalog_record!(SkillLevel.find(params[:id]), params[:skill_level].slice(:name, :rank, :description, :official))
    level_data(level)
  end

  desc 'List courses for curriculum administration'
  get '/courses' do
    require_competency_admin!
    Course.preload(:skill_frameworks, :course_unit_groups, :course_unit_definitions, :student_skill_caps,
                   course_skill_requirements: { skill_level: :skill })
          .order(:code, :version).map { |course| course_data(course) }
  end

  desc 'Download curriculum versions, unit placements and required skills'
  get '/courses/csv' do
    require_competency_admin!
    download_curriculum_csv('courses-and-units', CourseCsv.new.export)
  end

  desc 'Import curriculum versions, unit placements and required skills'
  params do
    requires :file, type: File
  end
  post '/courses/csv' do
    require_competency_admin!
    import_curriculum_csv(CourseCsv.new)
  end

  desc 'Create a course version'
  params do
    requires :course, type: Hash do
      requires :code, type: String
      requires :name, type: String
      requires :version, type: String
      requires :kind, type: String
      use :claim_limits
      optional :description, type: String
      optional :framework_ids, type: Array[Integer]
      optional :skill_level_ids, type: Array[Integer]
    end
  end
  post '/courses' do
    require_competency_admin!
    attributes = params[:course]
    course = Course.transaction do
      record = Course.create!(attributes.slice(:code, :name, :version, :kind, :description, :student_claim_cap))
      replace_skill_caps!(record, attributes[:student_skill_caps])
      record.skill_framework_ids = attributes[:framework_ids] || []
      replace_requirements!(record, :course_skill_requirements, attributes[:skill_level_ids] || [])
      record
    end
    course_data(course)
  end

  desc 'Update a course version'
  params do
    requires :course, type: Hash do
      optional :code, type: String
      optional :name, type: String
      optional :version, type: String
      optional :kind, type: String
      use :claim_limits
      optional :description, type: String
      optional :framework_ids, type: Array[Integer]
      optional :skill_level_ids, type: Array[Integer]
    end
  end
  put '/courses/:id' do
    require_competency_admin!
    attributes = params[:course]
    course = Course.find(params[:id])
    course.with_lock do
      if attributes.key?(:framework_ids)
        framework_ids = Array(attributes[:framework_ids])
        removed_ids = course.skill_framework_ids - framework_ids
        if course.course_skill_requirements.joins(:skill).exists?(skills: { skill_framework_id: removed_ids })
          error!({ error: 'Clear the required skill levels and save the course before removing their framework.' }, 422)
        end
        course.skill_framework_ids = framework_ids
      end
      course.update!(attributes.slice(:code, :name, :version, :kind, :description, :student_claim_cap))
      replace_skill_caps!(course, attributes[:student_skill_caps])
      if attributes.key?(:skill_level_ids)
        replace_requirements!(course, :course_skill_requirements, attributes[:skill_level_ids])
      end
    end
    course_data(course.reload)
  end

  desc 'Add an elective group to a course'
  params do
    requires :unit_group, type: Hash do
      requires :name, type: String
      optional :min_units, type: Integer
    end
  end
  post '/courses/:id/unit_groups' do
    require_competency_admin!
    course = Course.find(params[:id])
    attributes = params[:unit_group].slice(:name, :min_units)
    course.with_lock do
      position = (course.course_unit_groups.maximum(:position) || -1) + 1
      save_catalog_record!(course.course_unit_groups.build(position: position), attributes)
    end
    course_data(course.reload)
  end

  desc 'Update an elective group'
  params do
    requires :unit_group, type: Hash do
      optional :name, type: String
      optional :min_units, type: Integer
      optional :position, type: Integer
    end
  end
  put '/courses/:id/unit_groups/:group_id' do
    require_competency_admin!
    course = Course.find(params[:id])
    course.with_lock do
      save_catalog_record!(find_unit_group!(course, params[:group_id]), params[:unit_group].slice(:name, :min_units, :position))
    end
    course_data(course.reload)
  end

  desc 'Delete an elective group; its units become core'
  delete '/courses/:id/unit_groups/:group_id' do
    require_competency_admin!
    course = Course.find(params[:id])
    find_unit_group!(course, params[:group_id]).destroy!
    course_data(course.reload)
  end

  desc 'Add a unit definition to a course, or move it between core and a group'
  params do
    optional :course_unit_group_id, type: Integer
  end
  put '/courses/:id/unit_definitions/:unit_definition_id' do
    require_competency_admin!
    course = Course.find(params[:id])
    definition = UnitDefinition.find(params[:unit_definition_id])
    group = params[:course_unit_group_id] && find_unit_group!(course, params[:course_unit_group_id])
    row = course.course_unit_definitions.find_or_initialize_by(unit_definition: definition)
    save_catalog_record!(row, course_unit_group: group)
    course_data(course.reload)
  end

  desc 'Remove a unit definition from a course'
  delete '/courses/:id/unit_definitions/:unit_definition_id' do
    require_competency_admin!
    course = Course.find(params[:id])
    course.course_unit_definitions.where(unit_definition_id: params[:unit_definition_id]).destroy_all
    course_data(course.reload)
  end

  desc 'List unit definition versions'
  get '/unit_definitions' do
    require_competency_admin!
    UnitDefinition.preload(:student_skill_caps, unit_definition_skill_requirements: { skill_level: :skill })
                  .order(:code, :version).map { |definition| unit_definition_data(definition) }
  end

  desc 'Create a unit definition version'
  params do
    requires :unit_definition, type: Hash do
      use :claim_limits
      requires :code, type: String
      requires :name, type: String
      requires :version, type: String
      optional :description, type: String
      optional :skill_level_ids, type: Array[Integer]
    end
  end
  post '/unit_definitions' do
    require_competency_admin!
    attributes = params[:unit_definition]
    definition = UnitDefinition.transaction do
      record = UnitDefinition.create!(attributes.slice(:code, :name, :version, :description, :student_claim_cap))
      replace_skill_caps!(record, attributes[:student_skill_caps])
      replace_requirements!(record, :unit_definition_skill_requirements, attributes[:skill_level_ids] || [])
      record
    end
    unit_definition_data(definition)
  end

  desc 'Update a unit definition version'
  params do
    requires :unit_definition, type: Hash do
      use :claim_limits
      optional :code, type: String
      optional :name, type: String
      optional :version, type: String
      optional :description, type: String
      optional :skill_level_ids, type: Array[Integer]
    end
  end
  put '/unit_definitions/:id' do
    require_competency_admin!
    attributes = params[:unit_definition]
    definition = UnitDefinition.find(params[:id])
    if attributes[:code].present? && attributes[:code] != definition.code && definition.units.exists?
      error!({ error: 'Create a new unit definition before changing the code of a linked version' }, 422)
    end

    definition.with_lock do
      definition.update!(attributes.slice(:code, :name, :version, :description, :student_claim_cap))
      replace_skill_caps!(definition, attributes[:student_skill_caps])
      if attributes.key?(:skill_level_ids)
        replace_requirements!(definition, :unit_definition_skill_requirements, attributes[:skill_level_ids])
      end
    end
    unit_definition_data(definition.reload)
  end

  desc 'Set the level a unit definition requires for one skill'
  params do
    requires :skill_level_id, type: Integer
  end
  put '/unit_definitions/:id/skills/:skill_id' do
    require_competency_admin!
    definition = UnitDefinition.find(params[:id])
    level = SkillLevel.find_by(id: params[:skill_level_id], skill_id: params[:skill_id])
    error!({ error: 'That level does not belong to the selected skill' }, 422) unless level

    row = definition.unit_definition_skill_requirements.find_or_initialize_by(skill_id: level.skill_id)
    save_catalog_record!(row, skill_level: level)
    unit_definition_data(definition.reload)
  end

  desc 'Clear the level a unit definition requires for one skill'
  delete '/unit_definitions/:id/skills/:skill_id' do
    require_competency_admin!
    definition = UnitDefinition.find(params[:id])
    definition.unit_definition_skill_requirements.where(skill_id: params[:skill_id]).destroy_all
    unit_definition_data(definition.reload)
  end

  desc 'List the unit definition versions an offering can use'
  get '/units/:unit_id/unit_definition' do
    unit = Unit.find(params[:unit_id])
    error!({ error: 'Not authorised to view this unit' }, 403) unless authorise?(current_user, unit, :get_unit)

    unit_definition_assignment_data(unit).merge(
      options: UnitDefinition.where(code: unit.code).includes(:unit_definition_skill_requirements).order(:version).map do |definition|
        { id: definition.id, name: definition.name, version: definition.version, required_skill_count: definition.unit_definition_skill_requirements.size }
      end
    )
  end

  desc 'Assign a unit offering to a unit definition version'
  params do
    requires :unit_definition_id, type: Integer
  end
  put '/units/:unit_id/unit_definition' do
    unit = Unit.find(params[:unit_id])
    require_unit_definition_editor!(unit)
    definition = UnitDefinition.find(params[:unit_definition_id])
    error!({ error: 'The unit definition code must match the offering code' }, 422) unless definition.code == unit.code

    unit.update!(unit_definition: definition)
    unit.reload
    error!({ error: 'The unit definition update did not persist' }, 409) unless unit.unit_definition_id == definition.id

    unit_definition_assignment_data(unit)
  end

  desc 'Unlink a unit offering from its unit definition version'
  delete '/units/:unit_id/unit_definition' do
    unit = Unit.find(params[:unit_id])
    require_unit_definition_editor!(unit)
    unit.update!(unit_definition: nil)
    unit.reload
    error!({ error: 'The unit definition unlink did not persist' }, 409) unless unit.unit_definition_id.nil?

    unit_definition_assignment_data(unit)
  end

  desc 'Suggest skills for a unit from its definition and courses'
  get '/units/:unit_id/skill_suggestions' do
    unit = Unit.find(params[:unit_id])
    error!({ error: 'Not authorised to view unit skills' }, 403) unless authorise?(current_user, unit, :get_unit)

    definition = unit.unit_definition
    next [] unless definition

    required = definition.unit_definition_skill_requirements.includes(skill_level: :skill).map(&:skill_level)
    course_levels = CourseSkillRequirement.joins(course: :course_unit_definitions)
                                          .where(course_unit_definitions: { unit_definition_id: definition.id })
                                          .includes(skill_level: :skill)
                                          .map(&:skill_level)
    rows = required.map { |level| level_data(level).merge(source: 'unit_definition') } +
           course_levels.map { |level| level_data(level).merge(source: 'course') }
    rows.uniq { |row| row[:id] }
  end

  desc 'List the assigned and claimable levels for a student submission'
  get '/projects/:project_id/task_def_id/:task_definition_id/skill_claim_options' do
    project = Project.find(params[:project_id])
    unless current_user.id == project.user_id && authorise?(current_user, project, :make_submission)
      error!({ error: 'Not authorised to view these skill claims' }, 403)
    end

    definition = project.unit.task_definitions.find(params[:task_definition_id])
    if !definition.allow_student_skill_selection? || definition.group_set_id || definition.staff_managed_task?
      error!({ error: 'Student skill claims are unavailable for this task.' }, 403)
    end

    mappings = definition.task_definition_skill_mappings.includes(skill_level: :skill).to_a
    task = project.tasks.find_by(task_definition: definition) || Task.new(project: project, task_definition: definition)
    previous_claims = task.skill_evidences.current.student_selected.map do |claim|
      {
        skill_level_id: claim.skill_level_id, justification: claim.justification,
        verified_at: claim.verified_by_id && claim.verified_at
      }
    end
    {
      **student_skill_suggestions(project.unit, project.user_id),
      mappings: mappings.map { |row| requirement_data(row) },
      feedback_available: task.feedback_available?,
      previous_claims: previous_claims,
      allowed_level_ids: SkillClaimLimits.new(project).allowed_level_ids(mappings)
    }
  end

  desc 'List staff-defined skill mappings for a task definition'
  get '/units/:unit_id/task_definitions/:task_definition_id/skill_mappings' do
    unit = Unit.find(params[:unit_id])
    error!({ error: 'Not authorised to view task skills' }, 403) unless authorise?(current_user, unit, :get_unit)

    definition = unit.task_definitions.find(params[:task_definition_id])
    definition.task_definition_skill_mappings.includes(skill_level: :skill).map { |row| requirement_data(row) }
  end

  desc 'Replace staff-defined skill mappings for a task definition'
  params do
    requires :skill_level_ids, type: Array[Integer]
  end
  put '/units/:unit_id/task_definitions/:task_definition_id/skill_mappings' do
    unit = Unit.find(params[:unit_id])
    error!({ error: 'Not authorised to edit task skills' }, 403) unless authorise?(current_user, unit, :add_task_def)

    definition = unit.task_definitions.find(params[:task_definition_id])
    TaskDefinition.transaction do
      replace_requirements!(definition, :task_definition_skill_mappings, params[:skill_level_ids])
    end
    definition.task_definition_skill_mappings.includes(skill_level: :skill).map { |row| requirement_data(row) }
  end

  desc 'Show submitted and endorsed skills across enrolled units for one user'
  params do
    requires :id, type: Integer
  end
  get '/users/:id/skill_progress' do
    unless current_user.id == params[:id] || current_user.has_admin_capability? || current_user.has_auditor_capability?
      error!({ error: 'Not authorised to view skills across these units' }, 403)
    end

    user = User.find(params[:id])
    counts = user_evidence_counts(user)
    levels = SkillLevel.includes(:skill).where(id: counts.map(&:second).uniq)
    {
      user_name: "#{user.first_name} #{user.last_name}",
      levels: levels.map { |level| level_details(level) },
      units: user_skill_units(user, counts)
    }
  end

  desc 'Show skill opportunities and evidence for a project'
  get '/projects/:project_id/skill_progress' do
    project = Project.find(params[:project_id])
    error!({ error: 'Not authorised to view project skills' }, 403) unless authorise?(current_user, project, :get)

    definitions = project.unit.task_definitions.includes(task_definition_skill_mappings: { skill_level: :skill })
    tasks_by_definition = project.tasks.includes(skill_evidences: { skill_level: :skill }).index_by(&:task_definition_id)
    {
      unit_definition: project.unit.unit_definition && unit_definition_data(project.unit.unit_definition),
      tasks: definitions.map do |definition|
        task = tasks_by_definition[definition.id]
        evidence = if task
                     task.skill_evidences.select { |row| row.superseded_at.nil? && row.archived_at.nil? }.map do |row|
                       requirement_data(row).merge(evidence_id: row.id, submitted_at: row.submitted_at, endorsed_at: row.endorsed_at)
                     end
                   else
                     []
                   end
        {
          task_definition_id: definition.id,
          abbreviation: definition.abbreviation,
          name: definition.name,
          task_id: task&.id,
          status: task&.status&.to_s,
          skills: definition.task_definition_skill_mappings.map { |row| requirement_data(row) },
          evidence: evidence
        }
      end
    }
  end
end
