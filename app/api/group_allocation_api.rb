require 'grape'

#
# Preferences, staff priority rules and allocation for preferential group sets
#
class GroupAllocationApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers

  before do
    authenticated?
  end

  helpers do
    def load_group_set
      unit = Unit.find(params[:unit_id])
      [unit, unit.group_sets.find(params[:group_set_id])]
    end

    def own_project(unit)
      project = unit.active_projects.find_by(user_id: current_user.id)
      error!({ error: 'You are not enrolled in this unit' }, 403) if project.nil?
      project
    end

    def require_unit_permission(unit, action)
      error!({ error: 'Not authorised for this group set' }, 403) unless authorise?(current_user, unit, action)
    end

    # What the preferences page needs: the student's lists, which groups and
    # meeting times they can choose, and whether they can still change them.
    def preferences_response(group_set, project, list)
      {
        preferred: list.preferred_ids,
        avoid: list.avoid_ids,
        eligible_group_ids: group_set.eligible_group_ids_for(project),
        meeting_times: group_set.meeting_slots?,
        preferred_times: times_json(list.preferred_times),
        avoid_times: times_json(list.avoid_times),
        eligible_times: group_set.meeting_slots? ? times_json(group_set.meeting_times_for(project)) : [],
        open: group_set.preferences_open_for?(project),
        closes_at: group_set.allocated? ? group_set.late_preferences_due_at(project) : group_set.preferences_due_at
      }
    end

    def times_json(times)
      times.map { |day, time| { day: day, time: time } }
    end

    # nil when the request left the list out, so the saved times are kept
    def times_param(name)
      params[name]&.map { |entry| [entry[:day], entry[:time]] }
    end

    # Replaces a group's meeting slot rows (given or unavailable) with these tutorials
    def replace_slot_rows(rows, tutorial_ids)
      problems = []
      # A savepoint, so the rollback also works inside an outer transaction
      ActiveRecord::Base.transaction(requires_new: true) do
        rows.delete_all
        tutorial_ids.uniq.each do |tutorial_id|
          row = rows.create(tutorial_id: tutorial_id)
          problems.concat(row.errors.full_messages) unless row.persisted?
        end
        raise ActiveRecord::Rollback if problems.any?
      end
      error!({ error: problems.uniq.join('. ') }, 403) if problems.any?
    end
  end

  # ------------------------------------------------------------------------
  # Student preferences
  # ------------------------------------------------------------------------

  desc "Get the current student's preferences for a group set"
  params do
    requires :unit_id,      type: Integer, desc: 'The unit'
    requires :group_set_id, type: Integer, desc: 'The group set'
  end
  get '/units/:unit_id/group_sets/:group_set_id/preferences' do
    unit, group_set = load_group_set
    project = own_project(unit)
    preferences_response(group_set, project, GroupPreferenceList.new(group_set, project))
  end

  desc "Replace the current student's preferences for a group set"
  params do
    requires :unit_id,      type: Integer,        desc: 'The unit'
    requires :group_set_id, type: Integer,        desc: 'The group set'
    optional :preferred,    type: Array[Integer], desc: 'Group ids, first choice first', default: []
    optional :avoid,        type: Array[Integer], desc: 'Group ids to avoid', default: []
    optional :preferred_times, type: Array, desc: 'Meeting times, first choice first. Leave out to keep the saved times.' do
      requires :day,  type: String, desc: 'Meeting day, as on the tutorial'
      requires :time, type: String, desc: 'Meeting time, as on the tutorial'
    end
    optional :avoid_times, type: Array, desc: 'Meeting times to avoid. Leave out to keep the saved times.' do
      requires :day,  type: String, desc: 'Meeting day, as on the tutorial'
      requires :time, type: String, desc: 'Meeting time, as on the tutorial'
    end
  end
  put '/units/:unit_id/group_sets/:group_set_id/preferences' do
    unit, group_set = load_group_set
    project = own_project(unit)
    list = GroupPreferenceList.new(group_set, project)

    saved = list.replace(
      preferred: params[:preferred],
      avoid: params[:avoid],
      preferred_times: times_param(:preferred_times),
      avoid_times: times_param(:avoid_times)
    )
    error!({ error: list.errors.join('. ') }, 403) unless saved

    preferences_response(group_set, project, list)
  end

  desc 'Get every student preference for a group set (staff only)'
  params do
    requires :unit_id,      type: Integer, desc: 'The unit'
    requires :group_set_id, type: Integer, desc: 'The group set'
  end
  get '/units/:unit_id/group_sets/:group_set_id/preferences/all' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :get_students)

    groups = group_set.group_preferences.order(:project_id, :kind, :rank).group_by(&:project_id)
    times = group_set.meeting_time_preferences.order(:project_id, :kind, :rank).group_by(&:project_id)

    # A student may have listed only groups or only times
    (groups.keys | times.keys).sort.map do |project_id|
      group_rows = groups.fetch(project_id, [])
      time_rows = times.fetch(project_id, [])
      {
        project_id: project_id,
        preferred: group_rows.select(&:preferred?).map(&:group_id),
        avoid: group_rows.select(&:avoid?).map(&:group_id),
        preferred_times: times_json(time_rows.select(&:preferred?).map(&:time)),
        avoid_times: times_json(time_rows.select(&:avoid?).map(&:time))
      }
    end
  end

  # ------------------------------------------------------------------------
  # Staff priority rules
  # ------------------------------------------------------------------------

  desc 'List the staff priority rules for a group'
  params do
    requires :unit_id,      type: Integer, desc: 'The unit'
    requires :group_set_id, type: Integer, desc: 'The group set'
    requires :group_id,     type: Integer, desc: 'The group'
  end
  get '/units/:unit_id/group_sets/:group_set_id/groups/:group_id/priority_rules' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :get_students)

    group = group_set.groups.find(params[:group_id])
    present group.group_priority_rules, with: Entities::GroupPriorityRuleEntity
  end

  desc 'Add a staff priority rule to a group'
  params do
    requires :unit_id,          type: Integer, desc: 'The unit'
    requires :group_set_id,     type: Integer, desc: 'The group set'
    requires :group_id,         type: Integer, desc: 'The group'
    requires :kind,             type: String,  values: %w[student unit_result], desc: 'What the rule matches'
    requires :strength,         type: String,  values: %w[low medium high], desc: 'How strongly to prefer matching students'
    optional :project_id,       type: Integer, desc: 'The student, for student rules'
    optional :required_unit_id, type: Integer, desc: 'The other unit, for unit_result rules'
    optional :minimum_grade,    type: Integer, desc: 'Lowest grade that counts (0 P to 3 HD), for unit_result rules'
  end
  post '/units/:unit_id/group_sets/:group_set_id/groups/:group_id/priority_rules' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :update)

    group = group_set.groups.find(params[:group_id])
    rule = group.group_priority_rules.new(
      kind: params[:kind],
      strength: params[:strength],
      project_id: params[:project_id],
      required_unit_id: params[:required_unit_id],
      minimum_grade: params[:minimum_grade]
    )
    error!({ error: rule.errors.full_messages.join('. ') }, 403) unless rule.save

    present rule, with: Entities::GroupPriorityRuleEntity
  end

  desc 'Remove a staff priority rule from a group'
  params do
    requires :unit_id,      type: Integer, desc: 'The unit'
    requires :group_set_id, type: Integer, desc: 'The group set'
    requires :group_id,     type: Integer, desc: 'The group'
    requires :id,           type: Integer, desc: 'The rule'
  end
  delete '/units/:unit_id/group_sets/:group_set_id/groups/:group_id/priority_rules/:id' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :update)

    group_set.groups.find(params[:group_id]).group_priority_rules.find(params[:id]).destroy!
    true
  end

  # ------------------------------------------------------------------------
  # Meeting slots
  # ------------------------------------------------------------------------

  desc "Set a group's meeting slots: tutorials from the group set's meeting stream"
  params do
    requires :unit_id,      type: Integer,        desc: 'The unit'
    requires :group_set_id, type: Integer,        desc: 'The group set'
    requires :group_id,     type: Integer,        desc: 'The group'
    requires :tutorial_ids, type: Array[Integer], desc: 'The meeting slot tutorials'
  end
  put '/units/:unit_id/group_sets/:group_set_id/groups/:group_id/meeting_slots' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :update)

    group = group_set.groups.find(params[:group_id])
    replace_slot_rows(group.group_meeting_slots, params[:tutorial_ids])
    present group.reload, with: Entities::GroupEntity
  end

  desc 'Set the meeting slots a group cannot be given'
  params do
    requires :unit_id,      type: Integer,        desc: 'The unit'
    requires :group_set_id, type: Integer,        desc: 'The group set'
    requires :group_id,     type: Integer,        desc: 'The group'
    requires :tutorial_ids, type: Array[Integer], desc: 'The meeting slot tutorials the group cannot use'
  end
  put '/units/:unit_id/group_sets/:group_set_id/groups/:group_id/unavailable_slots' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :update)

    group = group_set.groups.find(params[:group_id])
    replace_slot_rows(group.group_unavailable_slots, params[:tutorial_ids])
    present group.reload, with: Entities::GroupEntity
  end

  # ------------------------------------------------------------------------
  # Allocation
  # ------------------------------------------------------------------------

  desc 'Show what allocation would do, without saving anything'
  params do
    requires :unit_id,      type: Integer, desc: 'The unit'
    requires :group_set_id, type: Integer, desc: 'The group set'
  end
  post '/units/:unit_id/group_sets/:group_set_id/allocation/preview' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :update)

    begin
      GroupAllocationRunner.new(group_set).preview
    rescue GroupAllocationRunner::NotPreferential => e
      error!({ error: e.message }, 403)
    end
  end

  desc 'Allocate students to groups and save the result. A group set can only be allocated once.'
  params do
    requires :unit_id,      type: Integer, desc: 'The unit'
    requires :group_set_id, type: Integer, desc: 'The group set'
  end
  post '/units/:unit_id/group_sets/:group_set_id/allocation' do
    unit, group_set = load_group_set
    require_unit_permission(unit, :update)

    begin
      GroupAllocationRunner.new(group_set).run!
    rescue GroupAllocationRunner::AlreadyAllocated, GroupAllocationRunner::NotPreferential => e
      error!({ error: e.message }, 403)
    end
  end
end
