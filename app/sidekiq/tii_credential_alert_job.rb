# frozen_string_literal: true

class TiiCredentialAlertJob
  include Sidekiq::Job

  sidekiq_options queue: 'parallel', retry: 5

  def perform(message, backtrace)
    error = StandardError.new(message)
    error.set_backtrace(backtrace)
    ErrorLogMailer.error_message('TII Credentials', "TII Error: #{message}", error).deliver_now
  end
end
