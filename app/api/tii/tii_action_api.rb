require 'grape'

module Tii
  class TiiActionApi < Grape::API
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers
    helpers PaginationHelpers
    include LogHelper

    before do
      authenticated?
    end

    desc 'Get the outstanding turn it in actions'
    params do
      optional :unit_id, type: Integer, desc: 'The id of the unit to filter by'
      optional :limit, type: Integer, desc: 'The maximum number of actions to return', default: 50
      optional :offset, type: Integer, desc: 'The offset to start from', default: 0
      optional :show_complete, type: Boolean, desc: 'Include complete actions?', default: false
      optional :query, type: String, desc: 'Filter by action details or error message'
      optional :sort, type: String, default: 'updated_at', values: %w[updated_at type last_run retries complete]
      optional :direction, type: String, default: 'desc', values: %w[asc desc]
      use :pagination, optional_page: true
    end
    get '/tii_actions' do
      unit = Unit.find(params[:unit_id]) if params[:unit_id].present?

      unless authorise?(current_user, User, :admin_units) || (unit.present? && authorise?(current_user, unit, :add_task_def))
        error!({ error: 'Not authorised access turn it in actions' }, 403)
      end

      result = if unit.present?
                 unit.tii_actions
               else
                 TiiAction.all
               end

      result = result.where(complete: false) unless params[:show_complete]
      params[:query].to_s.split.each do |term|
        pattern = "%#{TiiAction.sanitize_sql_like(term)}%"
        matching_description_types = {
          'TiiActionAcceptEula' => 'Accept Turnitin EULA for user',
          'TiiActionDeleteGroupAttachment' => 'Delete group attachment',
          'TiiActionDeleteSubmission' => 'Delete submission',
          'TiiActionFetchEula' => 'Fetch Tii EULA',
          'TiiActionFetchFeaturesEnabled' => 'Fetch Tii Features Enabled',
          'TiiActionGetViewUrl' => 'Get viewer url for of from',
          'TiiActionRegisterWebhook' => 'Register webhooks',
          'TiiActionUpdateTiiGroup' => 'Update assessment for in',
          'TiiActionUploadSubmission' => 'Upload for from',
          'TiiActionUploadTaskResources' => 'Upload assessment resources for in'
        }.filter_map do |type, text|
          type if text.downcase.include?(term.downcase)
        end
        matching_error_codes = TiiAction.error_codes.filter_map do |name, value|
          value if TiiAction.new(error_code: name).error_message.to_s.downcase.include?(term.downcase)
        end
        matches = TiiAction.where(
          '(tii_actions.type LIKE :pattern OR tii_actions.custom_error_message LIKE :pattern ' \
          'OR tii_actions.params LIKE :pattern OR EXISTS (' \
          'SELECT 1 FROM users WHERE users.id = tii_actions.entity_id ' \
          "AND tii_actions.entity_type = 'User' " \
          'AND (users.first_name LIKE :pattern OR users.last_name LIKE :pattern ' \
          'OR users.username LIKE :pattern)) OR EXISTS (' \
          'SELECT 1 FROM tii_submissions ' \
          'JOIN tasks ON tasks.id = tii_submissions.task_id ' \
          'JOIN projects ON projects.id = tasks.project_id ' \
          'JOIN users AS students ON students.id = projects.user_id ' \
          'JOIN task_definitions ON task_definitions.id = tasks.task_definition_id ' \
          'WHERE tii_actions.entity_type = :submission_type ' \
          'AND tii_submissions.id = tii_actions.entity_id ' \
          'AND (students.username LIKE :pattern OR tii_submissions.filename LIKE :pattern ' \
          'OR task_definitions.abbreviation LIKE :pattern)) OR EXISTS (' \
          'SELECT 1 FROM tii_group_attachments ' \
          'JOIN task_definitions ON task_definitions.id = tii_group_attachments.task_definition_id ' \
          'JOIN units ON units.id = task_definitions.unit_id ' \
          'WHERE tii_actions.entity_type = :attachment_type ' \
          'AND tii_group_attachments.id = tii_actions.entity_id ' \
          'AND (tii_group_attachments.filename LIKE :pattern OR task_definitions.abbreviation LIKE :pattern ' \
          'OR units.code LIKE :pattern)) OR EXISTS (' \
          'SELECT 1 FROM task_definitions JOIN units ON units.id = task_definitions.unit_id ' \
          'WHERE tii_actions.entity_type = :task_definition_type ' \
          'AND task_definitions.id = tii_actions.entity_id ' \
          'AND (task_definitions.name LIKE :pattern OR task_definitions.abbreviation LIKE :pattern ' \
          'OR units.code LIKE :pattern)))',
          submission_type: 'TiiSubmission',
          attachment_type: 'TiiGroupAttachment',
          task_definition_type: 'TaskDefinition',
          pattern: pattern
        )
        matches = matches.or(TiiAction.where(type: matching_description_types)) if matching_description_types.any?
        matches = matches.or(TiiAction.where(error_code: matching_error_codes)) if matching_error_codes.any?
        result = result.merge(matches)
      end

      if params[:page]
        sort_column = TiiAction.arel_table[params[:sort]]
        sort_order = params[:direction] == 'desc' ? sort_column.desc : sort_column.asc
        result = result.order(sort_order, :id)
        present_page result, entity: Tii::Entities::TiiActionEntity
      else
        present result.order('updated_at DESC').limit(params[:limit]).offset(params[:offset]), with: Tii::Entities::TiiActionEntity
      end
    end

    desc 'Trigger an action on the given group attachment'
    params do
      requires :action, type: String, desc: 'The action to perform: retry'
      # optional :unit_id, type: Integer, desc: 'The id of the unit to filter by'
    end
    put '/tii_actions/:id' do
      # unit = Unit.find(params[:unit_id]) if params[:unit_id].present?

      unless authorise?(current_user, User, :admin_units)
        error!({ error: 'Not authorised to retry tasks' }, 403)
      end

      action = TiiAction.find(params[:id])

      case params[:action]
      when 'retry'
        error!({ error: 'Retry in progress. Please wait.' }, 403) if action.retry
        action.perform_retry
      else
        error!({ error: 'Invalid action' }, 400)
      end
    end
  end
end
