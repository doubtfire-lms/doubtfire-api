require 'grape'

class UsersApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers
  helpers MimeCheckHelpers

  before do
    authenticated?
  end

  desc 'Get a page of users, optionally filtered by a search'
  params do
    optional :query, type: String, desc: 'Every word must match a name, nickname, username, email or student id'
    optional :page, type: Integer, default: 1, values: ->(value) { value.positive? }
    optional :per_page, type: Integer, default: 25, values: 1..100
    optional :sort, type: String, default: 'created_at', values: %w[created_at first_name last_name username email system_role observe_all_units]
    optional :direction, type: String, default: 'asc', values: %w[asc desc]
  end
  get '/users' do
    unless authorise? current_user, User, :list_users
      error!({ error: 'Cannot list users - not authorised' }, 403)
    end

    users = User.eager_load(:role)
    params[:query].to_s.split.each do |term|
      users = users.where(
        'users.first_name LIKE :term OR users.last_name LIKE :term OR users.nickname LIKE :term ' \
        'OR users.username LIKE :term OR users.email LIKE :term OR users.student_id LIKE :term',
        term: "%#{User.sanitize_sql_like(term)}%"
      )
    end

    sort_column = params[:sort] == 'system_role' ? 'roles.name' : "users.#{params[:sort]}"
    page_of_users = users.order(Arel.sql("#{sort_column} #{params[:direction]}"), 'users.id')
                         .offset((params[:page] - 1) * params[:per_page])
                         .limit(params[:per_page])

    present :users, page_of_users, with: Entities::UserEntity
    present :page, params[:page]
    present :per_page, params[:per_page]
    present :total, users.count
  end

  desc 'Get user'
  get '/users/:id', requirements: { id: /[0-9]*/ } do
    user = User.eager_load(:role).find(params[:id])
    unless (user.id == current_user.id) || (authorise? current_user, User, :get_user)
      error!({ error: "Cannot find User with id #{params[:id]}" }, 403)
    end

    present user, with: Entities::UserEntity
  end

  desc 'Get the units a user staffs or studies in'
  params do
    requires :id, type: Integer, desc: 'The user whose unit memberships to get'
  end
  get '/users/:id/unit_memberships' do
    unless authorise? current_user, User, :list_users
      error!({ error: 'Cannot view user unit memberships - not authorised' }, 403)
    end

    user = User.find(params[:id])
    memberships = user.unit_roles.includes(:role, unit: :teaching_period).map do |unit_role|
      unit = unit_role.unit
      {
        kind: 'staff',
        unit_id: unit.id,
        unit_code: unit.code,
        unit_name: unit.name,
        teaching_period_name: unit.teaching_period&.then { |period| "#{period.period} #{period.year}" },
        active: unit.active? && (unit.teaching_period.nil? || unit.teaching_period.active?),
        role: unit_role.observer_only? ? "#{unit_role.role.name} (observer)" : unit_role.role.name,
        start_date: unit.start_date
      }
    end

    user.projects.where(enrolled: true).includes(unit: :teaching_period).find_each do |project|
      unit = project.unit
      memberships << {
        kind: 'student',
        unit_id: unit.id,
        unit_code: unit.code,
        unit_name: unit.name,
        teaching_period_name: unit.teaching_period&.then { |period| "#{period.period} #{period.year}" },
        active: unit.active? && (unit.teaching_period.nil? || unit.teaching_period.active?),
        role: 'Student',
        project_id: project.id,
        start_date: unit.start_date
      }
    end

    memberships.sort_by { |membership| [-membership[:start_date].to_i, membership[:unit_code]] }
               .map { |membership| membership.except(:start_date) }
  end

  desc 'Get convenors'
  get '/users/convenors' do
    unless authorise? current_user, User, :get_staff_list
      error!({ error: 'Cannot list convenors - not authorised' }, 403)
    end

    present User.convenors, with: Entities::UserEntity
  end

  desc 'Get tutors'
  get '/users/tutors' do
    unless authorise? current_user, User, :get_staff_list
      error!({ error: 'Cannot list tutors - not authorised' }, 403)
    end

    present User.tutors.eager_load(:role), with: Entities::UserEntity
  end

  desc 'Update a user'
  params do
    requires :id, type: Integer, desc: 'The user id to update'
    requires :user, type: Hash do
      optional :first_name, type: String, desc: 'New first name for user'
      optional :last_name, type: String, desc: 'New last name for user'
      optional :email, type: String, desc: 'New email address for user'
      optional :student_id, type: String, desc: 'New student_id for user'
      optional :nickname, type: String, desc: 'New nickname for user'
      optional :system_role, type: String, desc: 'New role for user [Admin, Auditor, Convenor, Tutor, Student]'
      optional :observe_all_units, type: Boolean, desc: 'Grant read-only access to every unit'
      optional :receive_task_notifications, type: Boolean, desc: 'Allow user to be sent task notifications'
      optional :receive_portfolio_notifications, type: Boolean, desc: 'Allow user to be sent portfolio notifications'
      optional :receive_feedback_notifications, type: Boolean, desc: 'Allow user to be sent feedback notifications'
      optional :opt_in_to_research, type: Boolean, desc: 'Allow user to opt in to research conducted by Doubtfire'
      optional :has_run_first_time_setup, type: Boolean, desc: 'Whether or not user has run first-time setup'
      optional :timezone, type: String, desc: 'IANA timezone used to schedule the user\'s notifications'
      optional :auto_timezone, type: Boolean, desc: 'Whether the timezone follows the user\'s browser'
    end
  end
  put '/users/:id' do
    change_self = (params[:id] == current_user.id)

    params[:receive_portfolio_notifications] = true if params.key?(:receive_portfolio_notifications) && params[:receive_portfolio_notifications].nil?
    params[:receive_portfolio_notifications] = true if params.key?(:receive_feedback_notifications) && params[:receive_feedback_notifications].nil?
    params[:receive_portfolio_notifications] = true if params.key?(:receive_task_notifications) && params[:receive_task_notifications].nil?

    # can only modify if current_user.id is same as :id provided
    # (i.e., user wants to update their own data) or if update_user token
    if change_self || (authorise? current_user, User, :update_user)

      user = User.eager_load(:role).find(params[:id])

      if params[:user].key?(:observe_all_units) && (change_self || !current_user.has_admin_capability?)
        if params[:user][:observe_all_units] != user.observe_all_units?
          error!({ error: 'Only an administrator can change another user\'s Observe Units access' }, 403)
        end
        params[:user].delete(:observe_all_units)
      end

      user_parameters = ActionController::Parameters.new(params)
                                                    .require(:user)
                                                    .permit(
                                                      :first_name,
                                                      :last_name,
                                                      :email,
                                                      :student_id,
                                                      :nickname,
                                                      :receive_task_notifications,
                                                      :receive_portfolio_notifications,
                                                      :receive_feedback_notifications,
                                                      :opt_in_to_research,
                                                      :has_run_first_time_setup,
                                                      :timezone,
                                                      :auto_timezone,
                                                      :observe_all_units
                                                    )

      user.role = Role.student if user.role.nil?
      old_role = user.role

      # have to translate the system_role -> role
      # note we only let user_parameters role if we're actually *changing* the role
      # (i.e., not passing in the *same* role)
      #
      # You cannot change your own permissions
      #
      if !change_self && params[:user][:system_role] && old_role.name != params[:user][:system_role]
        user_parameters[:role] = params[:user][:system_role]
      end

      #
      # Only allow change of role if current user has permissions to demote/promote the user to the new role
      #
      if user_parameters[:role]
        # work out if promoting or demoting
        new_role = Role.with_name(user_parameters[:role])

        if new_role.nil?
          error!({ error: "No such role name #{user_parameters[:role]}" }, 403)
        end

        if old_role == Role.auditor
          action - :promote_user
        elsif new_role == Role.auditor
          action = old_role == Role.student ? :promote_user : :demote_user
        else
          action = new_role.id > old_role.id ? :promote_user : :demote_user
        end

        # current user not authorised to peform action with new role?
        unless authorise? current_user, User, action, User.get_change_role_perm_fn, [old_role.to_sym, new_role.to_sym]
          error!({ error: "Not authorised to #{action} user with id=#{params[:id]} to #{new_role.name}" }, 403)
        end
        # update :role to actual Role object rather than String type
        user_parameters[:role] = new_role
      end

      # Update changes made to user
      role = user_parameters[:role] || user.role
      observe_all_units = user_parameters.fetch(:observe_all_units, user.observe_all_units?)
      if observe_all_units && ![Role.tutor_id, Role.convenor_id].include?(role.id)
        error!({ error: 'Observe Units requires a Tutor or Convenor system role' }, 422)
      end

      user.update!(user_parameters)
      present user, with: Entities::UserEntity
    else
      error!({ error: "Cannot modify user with id=#{params[:id]} - not authorised" }, 403)
    end
  end

  desc 'Create user'
  params do
    requires :user, type: Hash do
      requires :first_name, type: String, desc: 'New first name for user'
      requires :last_name, type: String, desc: 'New last name for user'
      requires :email, type: String, desc: 'New email address for user'
      optional :student_id, type: String, desc: 'New student_id for user'
      requires :username, type: String,   desc: 'New username for user'
      requires :nickname, type: String,   desc: 'New nickname for user'
      requires :system_role, type: String, desc: 'New system role for user [Admin, Auditor, Convenor, Tutor, Student]'
    end
  end
  post '/users' do
    #
    # Only admins and convenors can create users
    #
    unless authorise? current_user, User, :create_user
      error!({ error: 'Not authorised to create new users' }, 403)
    end

    user_parameters = ActionController::Parameters.new(params)
                                                  .require(:user)
                                                  .permit(
                                                    :first_name,
                                                    :last_name,
                                                    :student_id,
                                                    :email,
                                                    :username,
                                                    :nickname
                                                  )

    # have to translate the system_role -> role
    user_parameters[:role] = params[:user][:system_role]

    #
    # Give new user their new role
    #
    new_role = Role.with_name(user_parameters[:role])
    if new_role.nil?
      error!({ error: "No such role name #{user_parameters[:role]}" }, 403)
    end

    #
    # Check permission to create user with this role
    #
    unless authorise? current_user, User, :create_user, User.get_change_role_perm_fn, [:nil, new_role.name.downcase.to_sym]
      error!({ error: "Not authorised to create new users with role #{new_role.name}" }, 403)
    end

    # update :role to actual Role object rather than String type
    user_parameters[:role] = new_role

    logger.info "#{current_user.username}: Created new user #{user_parameters[:username]} with role #{new_role.name}"

    user = User.create!(user_parameters)
    present user, with: Entities::UserEntity
  end

  desc 'Upload CSV of users'
  params do
    requires :file, type: File, desc: 'CSV upload file.'
  end
  post '/csv/users' do
    unless authorise? current_user, User, :upload_csv
      error!({ error: 'Not authorised to upload CSV of users' }, 403)
    end

    if params[:file].blank?
      error!({ error: "No file uploaded" }, 403)
    end

    path = params[:file][:tempfile].path

    # check mime is correct before uploading
    ensure_csv!(path)

    # Actually import...
    User.import_from_csv(current_user, File.new(path))
  end

  desc 'Download CSV of all users'
  get '/csv/users' do
    unless authorise? current_user, User, :download_system_csv
      error!({ error: 'Not authorised to download CSV of all users' }, 403)
    end

    content_type 'application/octet-stream'
    header['Content-Disposition'] = 'attachment; filename=doubtfire_users.csv'
    header['Access-Control-Expose-Headers'] = 'Content-Disposition'
    env['api.format'] = :binary
    User.export_to_csv
  end
end
