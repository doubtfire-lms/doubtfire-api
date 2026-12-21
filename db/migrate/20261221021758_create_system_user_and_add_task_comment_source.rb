class CreateSystemUserAndAddTaskCommentSource < ActiveRecord::Migration[8.0]
  SYSTEM_ROLE = 'System'.freeze
  SYSTEM_USERNAME = 'ontrack-system'.freeze
  SYSTEM_EMAIL = 'system@ontrack.invalid'.freeze

  class MigrationRole < ApplicationRecord
    self.table_name = 'roles'
  end

  class MigrationUser < ApplicationRecord
    self.table_name = 'users'
  end

  def up
    # Empty installations provision the built-in roles and first admin in db:init.
    author = connection.transaction { create_system_user } if MigrationUser.exists?

    add_column :task_comments, :source, :string, limit: 64, if_not_exists: true
    restore_system_comments(author) if author && !author.previously_new_record?
  end

  def down
    # Older versions can read ordinary text comments. Keep the author and all references intact.
    execute "UPDATE task_comments SET type = NULL WHERE type = 'SystemComment'"
    remove_column :task_comments, :source, if_exists: true
  end

  private

  def create_system_user
    roles = MigrationRole.where(name: SYSTEM_ROLE)
    role = roles.first_or_create!(description: 'Internal author for automatic task updates.')
    raise 'Expected exactly one role named System' unless roles.one? && role.name == SYSTEM_ROLE

    users = MigrationUser.where(role_id: role.id)
    if users.exists?
      user = users.sole
      return user if user.username == SYSTEM_USERNAME && user.email == SYSTEM_EMAIL &&
                     user.login_id.nil? && user.encrypted_password == ''

      raise 'The System role belongs to an unexpected account'
    end

    raise 'The system username is already in use' if MigrationUser.exists?(username: SYSTEM_USERNAME)
    raise 'The system email is already in use' if MigrationUser.exists?(email: SYSTEM_EMAIL)

    users.create!(
      username: SYSTEM_USERNAME, email: SYSTEM_EMAIL, login_id: nil, encrypted_password: '',
      first_name: 'OnTrack', last_name: 'System', nickname: 'SYSTEM',
      has_run_first_time_setup: true,
      receive_task_notifications: false,
      receive_feedback_notifications: false,
      receive_portfolio_notifications: false
    )
  end

  def restore_system_comments(author)
    # After a rollback the author still identifies automation, but the original reason is gone.
    execute <<~SQL
      UPDATE task_comments
      SET source = 'system',
          type = CASE WHEN type IS NULL AND content_type = 'text' THEN 'SystemComment' ELSE type END
      WHERE user_id = #{connection.quote(author.id)} AND source IS NULL
    SQL
  end
end
