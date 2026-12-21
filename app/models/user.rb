require 'bcrypt'
require 'authorisation_helpers'

# Modify the string class to fix the titilize issue where
# names could be stripped on import. Eg a blank name entered as "-"
#
# encoding: utf-8
class String
  def titleize()
    result = ActiveSupport::Inflector.titleize(self)
    return self if self.present? && result.blank?

    return result
  end
end

class User < ApplicationRecord
  SYSTEM_USERNAME = 'ontrack-system'.freeze

  scope :people, -> { where.not(username: SYSTEM_USERNAME) }

  def self.system
    eager_load(:role).find_by!(username: SYSTEM_USERNAME, roles: { name: 'System' })
  end

  def system?
    self[:username] == SYSTEM_USERNAME && role&.name == 'System'
  end

  def readonly?
    username_in_database == SYSTEM_USERNAME || super
  end

  has_many :course_enrolments, dependent: :destroy
  has_many :courses, through: :course_enrolments
  include AuthenticationHelpers

  include UserTiiModule

  before_update :reset_tii_eula_confirmation, if: :will_save_change_to_username?
  after_update :move_files_on_username_change, if: :saved_change_to_username?
  after_update :sign_out_on_username_change, if: :saved_change_to_username?
  after_update :refresh_notification_schedule, if: :saved_change_to_timezone?

  ###
  # Authentication
  ###

  # User authentication config
  if AuthenticationHelpers.aaf_auth?
    #
    # Decodes a JWS against the JWT secret, returning JWT data or nil if no data
    # could be decoded
    #
    def self.decode_jws(jws)
      JSON::JWT.decode(jws.to_s, Doubtfire::Application.credentials.secret_key_aaf)
    rescue
      nil
    end

    #
    # Validates a JSON web Signature against assertion rules. Returns false if
    # it could not be verified.
    #
    def valid_jwt?(jws)
      # 1. The signed JWT matches the JWT key
      jwt = User.decode_jws(jws)
      return false if jwt.nil?

      # 2. The `aud` claim matches the application URL
      aud_ok = jwt['aud'] == Doubtfire::Application.config.aaf[:audience_url]
      # 3. The `iss` claim has the correct issuer URL
      iss_ok = jwt['iss'] == Doubtfire::Application.config.aaf[:issuer_url]
      # 4. The time MUST >= nbf time and < exp claim
      time_ok = Time.zone.now >= Time.zone.at(jwt['nbf']) &&
                Time.zone.now <  Time.zone.at(jwt['exp'])
      # Assert all
      aud_ok && iss_ok && time_ok
    end
  else
    devise_keys = %i(registerable recoverable rememberable trackable validatable)
    strategy = AuthenticationHelpers.ldap_auth? ? :ldap_authenticatable : :database_authenticatable
    devise strategy, *devise_keys
  end

  #
  # We incorporate password details for local dev server - needed to keep devise happy
  #
  def password
    'password'
  end

  def password_confirmation
    'password'
  end

  def password=(value)
    self.encrypted_password = BCrypt::Password.create(value)
  end

  #
  # Authenticates a user against a piece of data
  #
  def authenticate?(data)
    return false if system?

    if aaf_auth?
      valid_jwt?(data)
    elsif ldap_auth?
      valid_ldap_authentication?(data)
    else
      valid_password?(data)
    end
  end

  # Record a completed interactive sign in. Signing in is also an access event.
  def record_sign_in!
    now = Time.current
    update!(last_sign_in_at: now, last_access_at: now)
  end

  # Refresh-token exchanges provide a low-write indication that the user is
  # still accessing OnTrack without updating the user on every API request.
  def record_access!
    update!(last_access_at: Time.current)
  end

  #
  # Force-generates a new authentication token, regardless of whether or not
  # it is actually expired
  #
  def generate_authentication_token!(remember: false, expiry: nil, token_type: :general, force_new: true)
    # Ensure this user is saved... so it has an id
    self.save unless self.persisted?
    expiry_duration =
      if token_type.to_sym == :refresh_token
        Doubtfire::Application.config.refresh_token_expiry
      else
        Doubtfire::Application.config.access_token_expiry
      end
    expiry ||= Time.zone.now + expiry_duration

    # Reuse tokens for up to 75% of their configured lifetime, then rotate early.
    token_reuse_duration = expiry_duration * 0.75

    # Get a recent token, or create a new one
    token = self.auth_tokens.where(token_type: token_type).last unless force_new
    if token.nil? || token.auth_token_expiry <= Time.zone.now || token.created_at <= Time.zone.now - token_reuse_duration
      token = AuthToken.generate(self, remember, expiry, token_type)
    end

    token
  end

  #
  # Generate an authentication token that will expire in 30 seconds
  #
  def generate_temporary_authentication_token!
    generate_authentication_token!(expiry: Time.zone.now + 30.seconds, token_type: :login)
  end

  #
  # Generate an authentication token for scorm asset retrieval
  #
  def generate_scorm_authentication_token!
    generate_authentication_token!(token_type: :scorm)
  end

  #
  # Generate an authentication token for unit content asset retrieval
  #
  def generate_content_authentication_token!
    generate_authentication_token!(token_type: :content)
  end

  #
  # Returns authentication of the user
  #
  def token_for_text?(a_token, token_type)
    return if system?

    tokens_to_check = self.auth_tokens
    tokens_to_check = tokens_to_check.where(token_type: token_type) if token_type.present?

    tokens_to_check.each do |token|
      if a_token == token.authentication_token
        return token
      end
    end
    return nil
  end

  ###
  # Schema
  ###

  # Model associations
  belongs_to  :role, optional: false # Foreign Key
  has_many    :unit_roles, dependent: :destroy, inverse_of: :user
  has_many    :projects, dependent: :restrict_with_exception, inverse_of: :user
  has_many    :engagements, dependent: :restrict_with_exception, inverse_of: :user
  has_many    :engagement_comments, dependent: :restrict_with_exception, inverse_of: :user
  has_many    :auth_tokens, dependent: :destroy, inverse_of: :user
  has_many    :comment_read_cursors, dependent: :destroy, inverse_of: :user
  has_many    :user_oauth_tokens, dependent: :destroy, inverse_of: :user
  has_many    :user_oauth_states, dependent: :destroy, inverse_of: :user
  has_one     :webcal, dependent: :destroy, inverse_of: :user
  has_many    :chip_usage, dependent: :destroy, inverse_of: :tutor, class_name: 'Feedback::ChipUsage'

  has_many    :marking_sessions, dependent: :destroy
  has_many    :received_notifications,
              class_name: 'Notification',
              foreign_key: :recipient_id,
              dependent: :destroy,
              inverse_of: :recipient
  has_many    :acted_notifications,
              class_name: 'Notification',
              foreign_key: :actor_id,
              dependent: :nullify,
              inverse_of: :actor
  has_many    :notification_unit_overrides, dependent: :destroy
  has_one     :notification_setting, dependent: :destroy

  # Model validations/constraints
  validates :first_name,  presence: true, allowed_characters: { type: :first_name }
  validates :last_name,   presence: true, allowed_characters: { type: :last_name }
  validates :nickname,    allowed_characters: { type: :preferred_name }, allow_blank: true
  validates :role_id,     presence: true
  validates :username,    presence: true, uniqueness: { case_sensitive: false }
  validates :email,       presence: true, uniqueness: { case_sensitive: false }, format: { with: /\A([^@\s]+)@((?:[-a-z0-9]+\.)+[a-z]{2,})\z/i }
  validates :student_id,  uniqueness: true, allow_nil: true
  validate :can_change_to_role?, if: :will_save_change_to_role_id?
  validate :timezone_supported, if: :will_save_change_to_timezone?
  validate :observe_all_units_requires_staff_role

  # Queries
  scope :tutors,    -> { joins(:role).where('roles.id = :tutor_role or roles.id = :convenor_role or roles.id = :admin_role or roles.id = :auditor_role', tutor_role: Role.tutor_id, convenor_role: Role.convenor_id, admin_role: Role.admin_id, auditor_role: Role.auditor_id) }
  scope :convenors, -> { joins(:role).where('roles.id = :convenor_role or roles.id = :admin_role or roles.id = :auditor_role', convenor_role: Role.convenor_id, admin_role: Role.admin_id, auditor_role: Role.auditor_id) }
  scope :admins,    -> { joins(:role).where('roles.id = :admin_role or roles.id = :auditor_role', admin_role: Role.admin_id, auditor_role: Role.auditor_id) }
  scope :auditors,  -> { joins(:role).where('roles.id = :auditor_role', auditor_role: Role.auditor_id) }

  def self.teaching(unit)
    User.joins(:unit_roles).where('unit_roles.unit_id = :unit_id and ( unit_roles.role_id = :tutor_role_id or unit_roles.role_id = :convenor_role_id) ', unit_id: unit.id, tutor_role_id: Role.tutor_id, convenor_role_id: Role.convenor_id)
  end

  # def username=(name)
  #   # strip S or s from start of ids in the form S1234567 or S123456X
  #   truncate_s_match = (name =~ /^[Ss]\d{6,10}([Xx]|\d)$/)
  #   name[0] = '' if !truncate_s_match.nil? && truncate_s_match.zero?
  #   self[:username] = name.downcase
  # end

  def can_change_to_role?
    new_role = self.role
    if new_role&.name == 'System'
      errors.add(:role, 'is reserved for the system account') unless new_record? && system?
      return
    end

    fail_if_in_unit_role = [Role.tutor, Role.convenor] if new_role == Role.student
    fail_if_in_unit_role = [Role.convenor] if new_role == Role.tutor
    fail_if_in_unit_role = [] if new_role == Role.admin || new_role == Role.convenor || new_role == Role.auditor

    for check_role in fail_if_in_unit_role do
      if unit_roles.where('role_id = :role_id', role_id: check_role.id).count > 0
        errors.add :role, "cannot be changed to #{new_role.name} because the user has a #{check_role.name} role in a unit"
      end
    end
  end

  def observe_all_units_requires_staff_role
    return unless observe_all_units?
    return if [Role.tutor_id, Role.convenor_id].include?(role_id)

    errors.add(:observe_all_units, 'requires a Tutor or Convenor system role')
  end

  def has_student_capability?
    !system?
  end

  def has_tutor_capability?
    role_id == Role.tutor_id || has_convenor_capability?
  end

  def has_convenor_capability?
    role_id == Role.convenor_id || has_admin_capability?
  end

  def has_admin_capability?
    role_id == Role.admin_id
  end

  def has_auditor_capability?
    role_id == Role.auditor_id
  end

  def self.get_change_role_perm_fn
    lambda do |role, perm_hash, other|
      from_role = other[0]
      to_role = other[1]

      (chg_roles = perm_hash[:change_role]) && # get the change role hash - ensure it exists
        (role_hash = chg_roles[role]) && # get the role from...
        (from_role_hash = role_hash[from_role]) && # get the role to from within the role from
        from_role_hash[to_role] # the permissions allowed
    end
  end

  #
  # Permissions around user data
  #
  def self.permissions
    # Change role permissons:
    #   who can change a Doubtfire user's role?
    change_role_permissions = {
      # The current_user's role is an Administrator
      admin: {
        # User being changed is an admin?
        #   An admin current_user can demote them to either a student, tutor or convenor
        admin: {     student: [:demote_user],
                     tutor: [:demote_user],
                     convenor: [:demote_user],
                     auditor: [:demote_user] },
        # User being changed is an auditor?
        #   An admin current_user can demote them to either a student, tutor or convenor
        #   An admin current_user can promote them to an admin
        auditor: {   student: [:promote_user],
                     tutor: [:promote_user],
                     convenor: [:promote_user],
                     admin: [:promote_user] },
        # User being changed is a convenor?
        #   An admin current_user can demote them to student or tutor or auditor
        #   An admin current_user can promote them to an admin
        convenor: {  student: [:demote_user],
                     tutor: [:demote_user],
                     admin: [:promote_user],
                     auditor: [:demote_user] },
        # User being changed is a tutor?
        #   An admin current_user can demote them to a student or auditor
        #   An admin current_user can promote them to a convenor, admin or auditor
        tutor: {     student: [:demote_user],
                     convenor: [:promote_user],
                     admin: [:promote_user],
                     auditor: [:demote_user] },
        # User being assigned is a student?
        #   An admin current_user can promote them to a tutor, convenor, admin or auditor
        student: {   tutor: [:promote_user],
                     convenor: [:promote_user],
                     admin: [:promote_user],
                     auditor: [:promote_user] },
        # User being assigned has no role?
        #   An admin current_user can create user to any role
        nil: {       student: [:create_user],
                     tutor: [:create_user],
                     convenor: [:create_user],
                     admin: [:create_user],
                     auditor: [:create_user] }
      },
      # The current_user's role is a Convenor
      convenor: {
        # User being assigned is an tutor?
        #   A convenor current_user can demote them to a student
        tutor: {     student: [:demote_user] },
        # User being assigned is an student?
        #   A convenor current_user can promote them to a student
        student: {   tutor: [:promote_user] },
        # User being assigned has no role?
        #   A convenor current_user can create a user to either a student or tutor role
        nil: {       student: [:create_user],
                     tutor: [:create_user] }
      }
    }

    # What can admins do with users?
    admin_role_permissions = [
      :create_user,
      :list_users,
      :update_user,
      :get_user,

      :upload_csv,
      :download_system_csv,
      :download_unit_csv,

      :create_unit,
      :admin_units,
      :convene_units,
      :get_all_units,
      :get_staff_list,
      :rollover,

      :get_unit_roles,

      :handle_teaching_period,
      :handle_campuses,
      :handle_activity_types,

      :get_teaching_periods,

      :admin_overseer,
      :use_overseer,

      :get_feedback_chips,
      :create_feedback_chips, # create global feedback chips
      :get_los,
      :update_glos,

      :get_scorm_token
    ]

    # What can auditors do with users?
    auditor_role_permissions = [
      :list_users,
      :get_staff_list,

      :get_unit_roles,
      :get_all_units,

      :audit_units,

      :get_teaching_periods,
      :use_overseer,
      :get_scorm_token,
      :get_feedback_chips
    ]

    # What can convenors do with users?
    convenor_role_permissions = [
      :get_all_units,
      :promote_user,
      :list_users,
      :create_user,
      :update_user,
      :demote_user,
      :upload_csv,
      :download_unit_csv,
      :create_unit,
      :get_unit_roles,
      :convene_units,
      :get_staff_list,
      :get_teaching_periods,
      :use_overseer,
      :get_scorm_token,

      :get_feedback_chips,
      :get_los
    ]

    # What can tutors do with users?
    tutor_role_permissions = [
      :get_unit_roles,
      :download_unit_csv,
      :get_teaching_periods,
      :get_scorm_token,

      :get_feedback_chips,
      :get_los
    ]

    # What can students do with users?
    student_role_permissions = [
      :get_teaching_periods,
      :get_scorm_token
    ]

    # Return the permissions hash
    {
      change_role: change_role_permissions,
      admin: admin_role_permissions,
      auditor: auditor_role_permissions,
      convenor: convenor_role_permissions,
      tutor: tutor_role_permissions,
      student: student_role_permissions
    }
  end

  def self.default
    user = new
    institution_email_domain = Doubtfire::Application.config.institution[:email_domain]
    user.username   = 'username'
    user.first_name = 'First'
    user.last_name  = 'Last'
    user.email      = "XXXXXXX@#{institution_email_domain}"
    user.nickname   = 'Nickname'
    user.role_id    = Role.student_id
    user
  end

  def self.role_for(user)
    user.role
  end

  def email_required?
    false
  end

  # Get all of the currently valid auth tokens
  def valid_auth_tokens
    auth_tokens.where("auth_token_expiry > :now", now: Time.zone.now)
  end

  def name
    fn = first_name.split.first
    # fn = nickname
    sn = last_name

    fn = "#{fn[0..11]}..." if fn.length > 15

    sn = "#{sn[0..11]}..." if sn.length > 15

    "#{fn} #{sn}"
  end

  # Users who have not signed in since timezones were added use the server's.
  def notification_timezone
    timezone.presence || NotificationSetting.default_digest_timezone
  end

  def sign_out_on_username_change
    auth_tokens.destroy_all
  end

  def move_files_on_username_change
    old_username = saved_change_to_username[0]

    # Move all files to the new username
    projects.find_each do |project|
      # Move the task files
      old_path = FileHelper.project_work_root(project, username: old_username)
      new_path = FileHelper.project_work_root(project, username: username)

      FileUtils.mv(old_path, new_path) if File.exist?(old_path)
      # rubocop:disable Rails/SkipsModelValidations
      project.tasks.where('portfolio_evidence IS NOT NULL').update_all("portfolio_evidence = REPLACE(portfolio_evidence, '#{FileHelper.sanitized_path(old_username)}', '#{FileHelper.sanitized_path(username)}')")
      # rubocop:enable Rails/SkipsModelValidations

      # Now move submission history files
      old_path = FileHelper.project_submission_history_dir(project, username: old_username)
      new_path = FileHelper.project_submission_history_dir(project, username: username)

      FileUtils.mv(old_path, new_path) if File.exist?(old_path)

      # Now move the portfolio folder
      old_path = FileHelper.student_portfolio_dir(project.unit, old_username, create: false)
      new_path = FileHelper.student_portfolio_dir(project.unit, username, create: false)

      FileUtils.mv(old_path, new_path) if File.exist?(old_path)

      # Lastly move the portfolio file
      old_path = "#{new_path}/#{old_username}-portfolio.pdf"
      new_path = "#{new_path}/#{username}-portfolio.pdf"

      FileUtils.mv(old_path, new_path) if File.exist?(old_path)
    end
  end

  def self.export_to_csv
    exportables = csv_columns.map { |col| col == 'role' ? 'role_id' : col }
    CSV.generate do |row|
      row << User.attribute_names.select { |attribute| exportables.include? attribute }.map do |attribute|
        # rename encrypted_password key to just password and role_id key to just role
        if attribute == 'encrypted_password'
          'password'
        elsif attribute == 'role_id'
          'role'
        else
          attribute
        end
      end
      User.people.order('id').each do |user|
        values = user.attributes.select { |attribute| exportables.include? attribute }.map do |key, value|
          # pass in a blank encrypted_password and the role name instead of just role_id
          if key == 'encrypted_password'
            ''
          elsif key == 'role_id'
            Role.find(value).name
          else
            value
          end
        end
        row << CsvHelper.escape_spreadsheet_formulas(values)
      end
    end
  end

  def self.missing_headers(row, headers)
    headers - row.to_hash.keys
  end

  def self.csv_columns
    %w(username first_name last_name email student_id nickname role)
  end

  def self.import_from_csv(current_user, file)
    success = []
    errors = []
    ignored = []

    data = FileHelper.read_file_to_str(file)

    CSV.parse(data,
              headers: true,
              header_converters: [->(i) { i.nil? ? '' : i }, :downcase, ->(hdr) { hdr.strip.tr(' ', '_') unless hdr.nil? }],
              converters: [->(body) { body&.encode('UTF-8', 'binary', invalid: :replace, undef: :replace, replace: '') }]).each do |row|
      next if row[0] =~ /(email)|(username)/

      begin
        missing = missing_headers(row, csv_columns)
        if missing.count > 0
          errors << { row: row, message: "Missing headers: #{missing.join(', ')}" }
          next
        end

        email = row['email']
        first_name = row['first_name']
        last_name = row['last_name']
        username = row['username']
        nickname = row['nickname']
        role = row['role']

        pass_checks = true
        %w(username email role first_name).each do |col|
          next if row[col].present?

          errors << { row: row, message: "The #{col} cannot be blank or empty" }
          pass_checks = false
          break
        end

        next unless pass_checks

        unless email =~ /\A([^@\s]+)@((?:[-a-z0-9]+\.)+[a-z]{2,})\z/i
          errors << { row: row, message: "Invalid email address (#{email})" }
          next
        end

        new_role = Role.with_name(role)
        username = username.downcase # ensure that find by username uses lowercase

        if username == SYSTEM_USERNAME
          errors << { row: row, message: 'The system account is reserved' }
          next
        end

        if new_role.nil?
          errors << { row: row, message: "Unable to find role #{new_role}" }
          next
        end

        #
        # If the current user is allowed to create a user in this role
        #
        if AuthorisationHelpers.authorise?(current_user, User, :create_user, User.get_change_role_perm_fn, [:nil, new_role.to_sym])
          #
          # Find and update or create
          #
          user = User.find_or_create_by(username: username) do |new_user|
            new_user.first_name         = first_name.titleize
            new_user.last_name          = last_name.titleize
            new_user.email              = email
            new_user.nickname           = nickname
            new_user.role_id            = new_role.id
            new_user.encrypted_password = BCrypt::Password.create('password')
          end

          # will not be persisted initially as password cannot be blank - so can check
          # which were created using this - will persist changes imported
          if user.new_record?
            user.save!
            success << { row: row, message: "Added user #{username} as #{role}." }
          else
            ignored << { row: row, message: "User #{username} already existed." }
          end
        end
      rescue Exception => e
        errors << { row: row, message: e.message }
      end
    end

    {
      success: success,
      ignored: ignored,
      errors: errors
    }
  end

  def get_marking_sessions(unit, start_date: nil, end_date: nil, timezone: nil)
    unit_role = unit.unit_role_for(self)
    unless unit_role.nil?
      unit_role.get_marking_sessions(start_date: start_date, end_date: end_date, timezone: timezone)
    end
  end

  private

  # Saving the settings picks up the new timezone and reschedules the next digest.
  def refresh_notification_schedule
    notification_setting&.save!
  end

  def timezone_supported
    return if timezone.nil? || ActiveSupport::TimeZone[timezone].present?

    errors.add(:timezone, 'must be a valid timezone')
  end
end
