module ApplicationCable
  class Connection < ActionCable::Connection::Base
    identified_by :current_user, :auth_token_id

    def connect
      token = find_verified_token
      self.current_user = token.user
      self.auth_token_id = token.id
      @token_check = event_loop.timer(30.seconds) { send_async :disconnect_if_token_invalid } if server
    end

    def disconnect
      @token_check&.shutdown
    end

    def disconnect_if_token_invalid
      return if AuthToken.general.where(id: auth_token_id, user_id: current_user.id)
                         .where('auth_token_expiry > ?', Time.current).exists?

      close(reason: ActionCable::INTERNAL[:disconnect_reasons][:unauthorized], reconnect: false)
    end

    protected

    def find_verified_token
      AuthenticationHelpers.cable_token_from_cookie(cookies[AuthenticationHelpers::CABLE_SESSION_COOKIE]) ||
        reject_unauthorized_connection
    end
  end
end
