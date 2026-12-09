require 'grape'

class LearningModulesApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers FileStreamHelper
  helpers MimeCheckHelpers

  before { authenticated? }

  helpers do
    def module_data(learning_module)
      {
        id: learning_module.id,
        name: learning_module.name,
        description: learning_module.description,
        task_definitions: learning_module.module_task_definitions.order(:name).map { |definition| definition_data(definition) }
      }
    end

    def definition_data(definition)
      definition.attributes.slice(*ModuleTaskDefinition::SHARED_TASK_ATTRIBUTES).merge(
        id: definition.id,
        learning_module_id: definition.learning_module_id,
        prerequisites: definition.module_task_prerequisites.map do |requirement|
          {
            id: requirement.id,
            module_task_definition_id: definition.id,
            prerequisite_id: requirement.prerequisite_id,
            required_state: requirement.required_state
          }
        end,
        overseer_steps: definition.overseer_steps.order(:sort_order).map { |step| step.attributes.except('module_task_definition_id', 'task_definition_id') },
        discussion_prompts: definition.discussion_prompts.order(priority: :desc).map { |prompt| prompt.attributes.except('module_task_definition_id', 'task_definition_id') },
        has_task_sheet: File.exist?(definition.shared_file_path(:task_sheet, create: false)),
        has_task_resources: File.exist?(definition.shared_file_path(:task_resources, create: false)),
        has_assessment_resources: File.exist?(definition.shared_file_path(:assessment_resources, create: false)),
        has_scorm_data: File.exist?(definition.shared_file_path(:scorm_data, create: false))
      )
    end

    def require_module_admin!
      error!({ error: 'Only administrators can edit learning modules' }, 403) unless current_user.has_admin_capability?
    end
  end

  desc 'List learning modules and their shared task definitions'
  get '/learning_modules' do
    unless current_user.has_tutor_capability?
      error!({ error: 'Not authorised to browse learning modules' }, 403)
    end

    LearningModule.includes(module_task_definitions: :module_task_prerequisites).order(:name).map { |mod| module_data(mod) }
  end

  desc 'Get the current student shared state for a module task'
  get '/module_tasks/:id' do
    module_task = ModuleTask.find(params[:id])
    error!({ error: 'Not authorised to read this module task' }, 403) unless module_task.user_id == current_user.id

    {
      id: module_task.id,
      module_task_definition_id: module_task.module_task_definition_id,
      status: module_task.status,
      submission_date: module_task.submission_date,
      completion_date: module_task.completion_date,
      quality_pts: module_task.quality_pts,
      submissions: module_task.task_submissions.order(:submission_time).map do |submission|
        {
          id: submission.id,
          submission_time: submission.submission_time,
          assessment_time: submission.assessment_time,
          outcome: submission.outcome,
          source_unit_id: submission.source_unit_id,
          assessor_id: submission.assessor_id
        }
      end
    }
  end

  desc 'Create a learning module'
  params do
    requires :name, type: String
    optional :description, type: String
  end
  post '/admin/learning_modules' do
    require_module_admin!
    module_data(LearningModule.create!(name: params[:name], description: params[:description]))
  end

  desc 'Update a learning module'
  params do
    optional :name, type: String
    optional :description, type: String
  end
  put '/admin/learning_modules/:id' do
    require_module_admin!
    mod = LearningModule.find(params[:id])
    mod.update!(declared(params, include_missing: false).except(:id))
    mod.slice(:id, :name, :description)
  end

  desc 'Create a shared module task definition'
  params do
    requires :name, type: String
    requires :abbreviation, type: String
    optional :description, type: String
    optional :upload_requirements, type: Array
    optional :max_quality_pts, type: Integer
    optional :requires_discussion, type: Boolean
    optional :staff_managed_task, type: Boolean
    optional :restrict_status_updates, type: Boolean
    optional :assessment_enabled, type: Boolean
    optional :scorm_enabled, type: Boolean
    optional :assess_in_portfolio_only, type: Boolean
    optional :overseer_image_id, type: Integer
    optional :plagiarism_warn_pct, type: Integer
    optional :similarity_language, type: String
    optional :use_resources_for_jplag_base_code, type: Boolean
    optional :lock_assessments_to_tutorial_stream, type: Boolean
    optional :scorm_allow_review, type: Boolean
    optional :scorm_bypass_test, type: Boolean
    optional :scorm_time_delay_enabled, type: Boolean
    optional :scorm_attempt_limit, type: Integer
  end
  post '/admin/learning_modules/:id/task_definitions' do
    require_module_admin!
    mod = LearningModule.find(params[:id])
    attributes = declared(params, include_missing: false).except(:id)
    definition_data(mod.module_task_definitions.create!(attributes))
  end

  desc 'Update a shared module task definition'
  params do
    optional :name, type: String
    optional :abbreviation, type: String
    optional :description, type: String
    optional :upload_requirements, type: Array
    optional :max_quality_pts, type: Integer
    optional :requires_discussion, type: Boolean
    optional :staff_managed_task, type: Boolean
    optional :restrict_status_updates, type: Boolean
    optional :assessment_enabled, type: Boolean
    optional :scorm_enabled, type: Boolean
    optional :assess_in_portfolio_only, type: Boolean
    optional :overseer_image_id, type: Integer
    optional :plagiarism_warn_pct, type: Integer
    optional :similarity_language, type: String
    optional :use_resources_for_jplag_base_code, type: Boolean
    optional :lock_assessments_to_tutorial_stream, type: Boolean
    optional :scorm_allow_review, type: Boolean
    optional :scorm_bypass_test, type: Boolean
    optional :scorm_time_delay_enabled, type: Boolean
    optional :scorm_attempt_limit, type: Integer
  end
  put '/admin/module_task_definitions/:id' do
    require_module_admin!
    definition = ModuleTaskDefinition.find(params[:id])
    definition.update!(declared(params, include_missing: false).except(:id))
    definition_data(definition)
  end

  desc 'Replace prerequisite rules for a shared task definition'
  params do
    requires :prerequisites, type: Array do
      requires :prerequisite_id, type: Integer
      requires :required_state, type: String
    end
  end
  put '/admin/module_task_definitions/:id/prerequisites' do
    require_module_admin!
    definition = ModuleTaskDefinition.find(params[:id])
    ActiveRecord::Base.transaction do
      definition.module_task_prerequisites.destroy_all
      params[:prerequisites].each do |row|
        prerequisite = ModuleTaskDefinition.find(row[:prerequisite_id])
        definition.module_task_prerequisites.create!(prerequisite: prerequisite, required_state: row[:required_state])
      end
      ModuleTaskPlacement.refresh_prerequisites!(definition)
    end
    definition_data(definition.reload)
  end

  desc 'Replace the shared Overseer steps for a module task definition'
  params do
    requires :steps, type: Array do
      requires :name, type: String
      requires :display_name, type: String
      requires :step_type, type: String
      requires :timeout, type: Integer
      requires :sort_order, type: Integer
      optional :run_command, type: String
      optional :description, type: String
      optional :display_description, type: String
      optional :enabled, type: Boolean
    end
  end
  put '/admin/module_task_definitions/:id/overseer_steps' do
    require_module_admin!
    definition = ModuleTaskDefinition.find(params[:id])
    ActiveRecord::Base.transaction do
      definition.overseer_steps.destroy_all
      params[:steps].each do |step|
        definition.overseer_steps.create!(
          step.slice(:name, :display_name, :step_type, :timeout, :sort_order, :run_command,
                     :description, :display_description, :enabled)
        )
      end
      definition.update_unit_placement_details!
    end
    definition_data(definition.reload)
  end

  desc 'Replace shared discussion prompts for a module task definition'
  params do
    requires :prompts, type: Array do
      requires :content, type: String
      requires :priority, type: Integer
    end
  end
  put '/admin/module_task_definitions/:id/discussion_prompts' do
    require_module_admin!
    definition = ModuleTaskDefinition.find(params[:id])
    ActiveRecord::Base.transaction do
      definition.discussion_prompts.destroy_all
      params[:prompts].each do |prompt|
        definition.discussion_prompts.create!(content: prompt[:content], priority: prompt[:priority])
      end
      definition.update_unit_placement_details!
    end
    definition_data(definition.reload)
  end

  desc 'Upload a shared task sheet or resource archive'
  params do
    requires :file, type: File
  end
  post '/admin/module_task_definitions/:id/files/:kind' do
    require_module_admin!
    definition = ModuleTaskDefinition.find(params[:id])
    kind = params[:kind]
    error!({ error: 'Unknown module task file type' }, 400) unless %w[task_sheet task_resources assessment_resources assessment_script scorm_data].include?(kind)
    if kind == 'task_sheet'
      check_mime_against_list! params[:file][:tempfile].path, 'pdf', ['application/pdf']
    elsif kind != 'assessment_script'
      check_mime_against_list! params[:file][:tempfile].path, 'zip', ['application/zip', 'application/octet-stream']
    end
    path = definition.shared_file_path(params[:kind])
    FileUtils.cp(params[:file][:tempfile].path, path)
    FileUtils.chmod(0o644, path)
    definition_data(definition)
  end

  desc 'Remove a shared task file'
  delete '/admin/module_task_definitions/:id/files/:kind' do
    require_module_admin!
    definition = ModuleTaskDefinition.find(params[:id])
    error!({ error: 'Unknown module task file type' }, 400) unless %w[task_sheet task_resources assessment_resources assessment_script scorm_data].include?(params[:kind])

    FileUtils.rm_f(definition.shared_file_path(params[:kind], create: false))
    definition_data(definition)
  end

  desc 'Download a shared task sheet or resource archive'
  get '/module_task_definitions/:id/files/:kind' do
    definition = ModuleTaskDefinition.find(params[:id])
    kind = params[:kind]
    error!({ error: 'Unknown module task file type' }, 404) unless %w[task_sheet task_resources assessment_resources assessment_script scorm_data].include?(kind)
    permission = %w[assessment_resources assessment_script].include?(kind) ? :add_task_def : :get_unit
    unless current_user.has_admin_capability? || definition.task_definitions.includes(:unit).any? { |placement| authorise?(current_user, placement.unit, permission) }
      error!({ error: 'Not authorised to read module task files' }, 403)
    end
    path = definition.shared_file_path(kind, create: false)
    error!({ error: 'File missing' }, 404) unless File.file?(path)

    mime_type = { 'task_sheet' => 'application/pdf', 'assessment_script' => 'text/plain' }.fetch(kind, 'application/zip')
    content_type(mime_type)
    env['api.format'] = :binary
    stream_file(path)
  end

  desc 'Place a module task in a unit with all required prerequisites'
  params do
    requires :target_grade, type: Integer
    requires :weighting, type: Integer
    requires :start_date, type: Date
    requires :target_date, type: Date
    optional :due_date, type: Date
    optional :submission_opens_on, type: Date
    optional :tutorial_stream_abbr, type: String
  end
  post '/units/:unit_id/module_task_definitions/:id' do
    unit = Unit.find(params[:unit_id])
    error!({ error: 'Not authorised to add a task to this unit' }, 403) unless authorise?(current_user, unit, :add_task_def)

    definition = ModuleTaskDefinition.find(params[:id])
    stream = params[:tutorial_stream_abbr].present? ? unit.tutorial_streams.find_by!(abbreviation: params[:tutorial_stream_abbr]) : nil
    settings = {
      target_grade: params[:target_grade],
      weighting: params[:weighting],
      start_date: params[:start_date],
      target_date: params[:target_date],
      due_date: params[:due_date],
      submission_opens_on: params[:submission_opens_on],
      tutorial_stream: stream
    }
    placement = ModuleTaskPlacement.add!(unit: unit, definition: definition, settings: settings)
    present placement, with: Entities::TaskDefinitionEntity, my_role: unit.role_for(current_user)
  end
end
