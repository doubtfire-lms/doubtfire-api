module ApplicationCable
  class Connection < ActionCable::Connection::Base
    identified_by :current_user

    def connect
      self.current_user = find_verified_user
    end

    protected

    def find_verified_user
      AuthenticationHelpers.cable_user_from_cookie(cookies[AuthenticationHelpers::CABLE_SESSION_COOKIE]) ||
        reject_unauthorized_connection
    end
  end
end
