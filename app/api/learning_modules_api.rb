require 'grape'

class LearningModulesApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  before { authenticated? }

  rescue_from SidekiqUniqueJobs::Conflict do
    error!({ error: 'A module task in this selection is already being updated. Try again when its job finishes.' }, 409)
  end

  helpers do
    def teaching_unit_for_placement
      unit = Unit.find(params[:unit_id])
      error!({ error: 'Not authorised to add a task to this unit' }, 403) unless authorise?(current_user, unit, :add_task_def)
      error!({ error: 'A learning module cannot import tasks' }, 422) if unit.learning_module?

      unit
    end

    def module_task_definitions
      TaskDefinition.joins(:unit).where(units: { learning_module: true })
    end
  end

  desc 'List tasks from learning module units for the import picker'
  get '/learning_modules' do
    unless authorise?(current_user, User, :convene_units) || current_user.unit_roles.exists?(role_id: Role.convenor_id)
      error!({ error: 'Not authorised to browse learning modules' }, 403)
    end

    Unit.where(learning_module: true).includes(task_definitions: :task_prerequisites).order(:name).map do |unit|
      {
        id: unit.id,
        name: unit.name,
        description: unit.description,
        task_definitions: unit.task_definitions.sort_by(&:name).map do |definition|
          definition.slice(:id, :name, :abbreviation, :description, :lock_assessments_to_tutorial_stream).merge(
            prerequisite_ids: definition.task_prerequisites.map(&:prerequisite_id)
          )
        end
      }
    end
  end

  desc "List learning modules requested by the current student's active units"
  get '/learning_modules/enrolled' do
    StudentLearningModules.new(current_user).list
  end

  desc "Open the current student's learning module project"
  params do
    requires :id, type: Integer
  end
  post '/learning_modules/enrolled/:id/project' do
    module_unit = StudentLearningModules.new(current_user).module_for(params[:id])
    error!({ error: 'This module is unavailable' }, 404) unless module_unit

    { project_id: Project.for_module_student!(module_unit, current_user).id }
  end

  desc 'Get the current student shared state for a module task'
  get '/module_tasks/:id' do
    module_task = Task.joins(project: :unit).where(units: { learning_module: true }).find(params[:id])
    teaching_units = Project.where(user_id: current_user.id, enrolled: true).select(:unit_id)
    unless module_task.project.user_id == current_user.id &&
           TaskDefinition.exists?(module_task_definition_id: module_task.task_definition_id, unit_id: teaching_units)
      error!({ error: 'Not authorised to read this module task' }, 403)
    end

    {
      id: module_task.id,
      module_task_definition_id: module_task.task_definition_id,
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
    unit = teaching_unit_for_placement
    definition = module_task_definitions.find(params[:id])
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

  desc 'Place selected module tasks and their prerequisites using unit defaults'
  params do
    requires :task_definition_ids, type: Array[Integer], allow_blank: false
  end
  post '/units/:unit_id/module_task_definitions' do
    unit = teaching_unit_for_placement
    definitions = module_task_definitions.find(params[:task_definition_ids].uniq)
    target_date = unit.end_date&.to_date || 2.weeks.from_now.to_date
    settings = {
      target_grade: unit.grade_values.first,
      weighting: 4,
      start_date: unit.start_date&.to_date || Date.current,
      target_date: target_date,
      due_date: target_date
    }
    placements = ModuleTaskPlacement.add_all!(unit: unit, definitions: definitions, settings: settings)
    present placements, with: Entities::TaskDefinitionEntity, my_role: unit.role_for(current_user)
  end
end
