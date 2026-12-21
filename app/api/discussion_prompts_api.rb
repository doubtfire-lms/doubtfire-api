require 'grape'

class DiscussionPromptsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers

  before do
    authenticated?
  end

  desc "Get all the discussion prompts for a task definition"
  params do
    requires :task_definition_id, type: Integer, desc: 'Task definition to fetch discussion prompts for'
  end
  get '/task_definitions/:task_definition_id/discussion_prompts' do
    task_definition = TaskDefinition.find(params[:task_definition_id])

    unless authorise? current_user, task_definition, :get_discussion_prompt
      error!({ error: 'You do not have permission to access this project' }, 403)
    end

    result = task_definition.effective_discussion_prompts
                            .order(priority: :desc)

    present result, with: Entities::DiscussionPromptEntity, user: current_user
  end

  desc "Create a new discussion prompt for a task definition"
  params do
    requires :task_definition_id, type: Integer, desc: 'Task definition to fetch discussion prompts for'
    requires :content, type: String, desc: 'Discussion prompt content'
    requires :priority, type: Integer, desc: 'The priority of the disucssion prompt'
  end
  post '/task_definitions/:task_definition_id/discussion_prompts' do
    task_definition = TaskDefinition.find(params[:task_definition_id])
    error!({ error: 'Module prompts are managed on the learning module' }, 403) if task_definition.module_task_definition

    unless authorise? current_user, task_definition, :create_discussion_prompt
      error!({ error: 'You do not have permission to access this project' }, 403)
    end

    unit = task_definition.unit

    content = params[:content].to_s
    priority = params[:priority].to_i

    discussion_prompt = DiscussionPrompt.create!({
                                                   task_definition: task_definition,
                                                   content: content,
                                                   priority: priority
                                                 })

    present discussion_prompt, with: Entities::DiscussionPromptEntity
  end

  desc "Update a discussion prompt for a task definition"
  params do
    requires :task_definition_id, type: Integer, desc: 'Task definition to fetch discussion prompts for'
    requires :content, type: String, desc: 'Discussion prompt content'
    requires :priority, type: Integer, desc: 'The priority of the disucssion prompt'
    requires :id, type: Integer, desc: 'The ID of the discussion prompt'
  end
  put '/task_definitions/:task_definition_id/discussion_prompts/:id' do
    task_definition = TaskDefinition.find(params[:task_definition_id])
    error!({ error: 'Module prompts are managed on the learning module' }, 403) if task_definition.module_task_definition

    unless authorise? current_user, task_definition, :create_discussion_prompt
      error!({ error: 'You do not have permission to access this project' }, 403)
    end

    discussion_prompt = task_definition.discussion_prompts.find(params[:id])

    content = params[:content].to_s
    priority = params[:priority].to_i

    discussion_prompt.update({
                               task_definition: task_definition,
                               content: content,
                               priority: priority
                             })
  end

  desc "Delete a discussion prompt for a task definition"
  params do
    requires :task_definition_id, type: Integer, desc: 'Task definition to fetch discussion prompts for'
    requires :id, type: Integer, desc: 'The ID of the discussion prompt'
  end
  delete '/task_definitions/:task_definition_id/discussion_prompts/:id' do
    task_definition = TaskDefinition.find(params[:task_definition_id])
    error!({ error: 'Module prompts are managed on the learning module' }, 403) if task_definition.module_task_definition

    unless authorise? current_user, task_definition, :create_discussion_prompt
      error!({ error: 'You do not have permission to access this project' }, 403)
    end

    discussion_prompt = task_definition.discussion_prompts.find(params[:id])

    discussion_prompt.destroy!
    present discussion_prompt.destroyed?, with: Grape::Presenters::Presenter
  end

  desc "Get all the discussion prompts for a project"
  params do
    requires :project_id, type: Integer, desc: 'Project to fetch discussion prompts for'
  end
  get 'projects/:project_id/discussion_prompts' do
    project = Project.find(params[:project_id])

    # TODO: should convenor permissions exist on the project ?
    unless authorise? current_user, project, :get_discussion_prompt
      error!({ error: 'You do not have permission to access this project' }, 403)
    end

    tasks_to_discuss = project.tasks.where(task_status: [TaskStatus.discuss, TaskStatus.rediscuss, TaskStatus.attention_required, TaskStatus.demonstrate])

    # Imported prompts belong to the module, but the tutor view resolves tasks in the teaching unit.
    result = DiscussionPrompt
             .joins('INNER JOIN task_definitions ON discussion_prompts.task_definition_id = ' \
                    'COALESCE(task_definitions.module_task_definition_id, task_definitions.id)')
             .where(task_definitions: { id: tasks_to_discuss.select(:task_definition_id) })
             .select(:id, :content, :priority, 'task_definitions.id AS task_definition_id')
             .order('task_definitions.abbreviation ASC, discussion_prompts.priority DESC')
             .readonly

    present result, with: Entities::DiscussionPromptEntity, user: current_user
  end

end
