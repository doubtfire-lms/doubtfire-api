require 'grape'

class MarkingSessionsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers

  format :json
  prefix :api

  before do
    authenticated?
  end

  # Raw marking session data endpoints
  desc "Retrieve all marking session records for a unit"
  params do
    requires :unit_id, type: Integer, desc: "Unit ID"
    optional :start_date, type: Date, desc: "Start date for analytics"
    optional :end_date, type: Date, desc: "End date for analytics"
    optional :timezone, type: String, desc: "Requested timezone to search sessions for"
  end
  get '/units/:unit_id/marking_sessions' do
    unit = Unit.find(params[:unit_id])

    unless authorise?(current_user, unit, :get_tutor_times)
      error!({ error: "You are not authorised to view marking sessions for this unit" }, 403)
    end

    unit_role = unit.unit_role_for(current_user)
    unless unit_role || current_user.role == Role.admin || current_user.observe_all_units?
      error!({ error: "You are not authorised to view marking sessions for this unit" }, 403)
    end

    tz = Time.zone
    tz = ActiveSupport::TimeZone[params[:timezone]] if params[:timezone]

    end_date = if params[:end_date].present?
                 tz.parse(params[:end_date].to_s).end_of_day
               else
                 tz.today.end_of_day
               end

    start_date = if params[:start_date].present?
                   tz.parse(params[:start_date].to_s).beginning_of_day
                 else
                   (end_date - 7.days).beginning_of_day
                 end

    sessions = MarkingSession
               .includes(:session_activities)
               .where(unit: unit)
               .where(start_time: start_date..end_date)

    if unit_role && unit_role.role != Role.convenor && !current_user.has_admin_capability?
      sessions = sessions.where(user_id: current_user.id)
    end

    present sessions, with: Entities::MarkingSessionEntity,
                      include_assessed_projects: authorise?(current_user, unit, :view_convenor_dashboard)
  end

  desc 'Retrieve weekly TA workload outside tutorials'
  params do
    requires :unit_id, type: Integer
    requires :week_start, type: Date
    requires :timezone, type: String
  end
  get '/units/:unit_id/ta_workload' do
    unit = Unit.find(params[:unit_id])
    unless authorise?(current_user, unit, :view_convenor_dashboard)
      error!({ error: 'Not authorised to view TA workload for this unit' }, 403)
    end

    timezone = Time.find_zone(params[:timezone])
    error!({ error: 'Invalid timezone' }, 400) unless timezone
    error!({ error: 'Week must start on Monday' }, 400) unless params[:week_start].monday?

    TaWorkloadReport.new(unit, timezone, params[:week_start]).rows
  end

  desc 'Retrieve whole-unit feedback wait and estimated marking time by task definition'
  params do
    requires :unit_id, type: Integer
  end
  get '/units/:unit_id/task_turnaround' do
    unit = Unit.find(params[:unit_id])
    unless authorise?(current_user, unit, :view_convenor_dashboard)
      error!({ error: 'Not authorised to view task turnaround for this unit' }, 403)
    end

    rows = RefreshTaskTurnaroundJob.cached_rows(unit.id)
    if rows.nil?
      RefreshTaskTurnaroundJob.perform_async(unit.id)
      status 202
      header 'Retry-After', '2'
    end

    { unit_id: unit.id, task_definitions: rows }
  end
end
