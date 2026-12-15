# frozen_string_literal: true

class SendUsernameChangeAlertJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel', retry: 5

  def perform(message)
    raise 'Error email address is not configured' if Doubtfire::Application.config.email_errors_to.blank?

    ErrorLogMailer.error_message('Username changed', message, StandardError.new('Username change requires review')).deliver_now
  end
end
