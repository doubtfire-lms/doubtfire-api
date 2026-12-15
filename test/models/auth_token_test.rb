require "test_helper"

class AuthTokenTest < ActiveSupport::TestCase
  def test_token_is_unique
    # Create a token...
    user = FactoryBot.create(:user)
    token = user.generate_authentication_token!

    # Try to duplicate
    t1 = AuthToken.create(user_id: user.id, authentication_token: token.authentication_token, auth_token_expiry: token.authentication_token)

    assert_not t1.valid?
  end

  def test_clean_up
    # Create a token...
    user = FactoryBot.create(:user)
    token = user.generate_authentication_token!

    token.auth_token_expiry = Time.zone.now - 1.second
    token.save

    AuthToken.destroy_old_tokens

    assert_raises(ActiveRecord::RecordNotFound) { token.reload }
  end

  def test_destroying_general_token_disconnects_its_cable_connections
    user = FactoryBot.create(:user)
    token = user.generate_authentication_token!
    disconnect_reconnect = nil
    remote_connection = Object.new
    remote_connection.define_singleton_method(:disconnect) { |reconnect:| disconnect_reconnect = reconnect }

    ActionCable.server.remote_connections.stub(:where, lambda { |identifiers|
      assert_equal({ current_user: user, auth_token_id: token.id }, identifiers)
      remote_connection
    }) do
      token.destroy!
    end

    assert_equal false, disconnect_reconnect
  end
end
