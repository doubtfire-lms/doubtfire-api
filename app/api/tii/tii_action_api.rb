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
      optional :query, type: String, desc: 'Filter by action type, user or custom error message'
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
        result = result.where(
          '(tii_actions.type LIKE :pattern OR tii_actions.custom_error_message LIKE :pattern ' \
          'OR tii_actions.params LIKE :pattern OR EXISTS (' \
          'SELECT 1 FROM users WHERE users.id = tii_actions.entity_id ' \
          "AND tii_actions.entity_type = 'User' " \
          'AND (users.first_name LIKE :pattern OR users.last_name LIKE :pattern ' \
          'OR users.username LIKE :pattern)))',
          pattern: pattern
        )
      end

      if params[:page]
        result = result.order(Arel.sql("tii_actions.#{params[:sort]} #{params[:direction]}"), 'tii_actions.id')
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
