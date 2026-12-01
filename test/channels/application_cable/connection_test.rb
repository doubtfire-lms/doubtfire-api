require "test_helper"

module ApplicationCable
  class ConnectionTest < ActionCable::Connection::TestCase
    def test_connects_with_cable_cookie
      user = FactoryBot.create(:user)
      token = user.generate_authentication_token!
      cookies[AuthenticationHelpers::CABLE_SESSION_COOKIE] = cable_cookie_for(token)

      connect

      assert_equal user, connection.current_user
    end

    def test_rejects_missing_cookie_even_with_url_token
      user = FactoryBot.create(:user)
      token = user.generate_authentication_token!

      assert_reject_connection { connect params: { username: user.username, auth_token: token.authentication_token } }
    end

    def test_rejects_tampered_cookie
      token = FactoryBot.create(:user).generate_authentication_token!
      cookies[AuthenticationHelpers::CABLE_SESSION_COOKIE] = "#{cable_cookie_for(token)}tampered"

      assert_reject_connection { connect }
    end

    def test_rejects_expired_token
      user = FactoryBot.create(:user)
      token = user.generate_authentication_token!
      cookies[AuthenticationHelpers::CABLE_SESSION_COOKIE] = cable_cookie_for(token)
      token.update!(auth_token_expiry: 1.minute.ago)

      assert_reject_connection { connect }
    end

    def test_rejects_revoked_token
      token = FactoryBot.create(:user).generate_authentication_token!
      cookies[AuthenticationHelpers::CABLE_SESSION_COOKIE] = cable_cookie_for(token)
      token.destroy!

      assert_reject_connection { connect }
    end

    private

    def cable_cookie_for(token)
      Rails.application.message_verifier(AuthenticationHelpers::CABLE_SESSION_PURPOSE)
           .generate(token.id, expires_at: token.auth_token_expiry, purpose: AuthenticationHelpers::CABLE_SESSION_PURPOSE)
    end
  end
end
