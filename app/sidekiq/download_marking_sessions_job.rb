require 'csv'

class DownloadMarkingSessionsJob
  include Sidekiq::Job
  include Sidekiq::Status::Worker
  include LogHelper
  include ApplicationHelper
  include FileHelper
  include MimeCheckHelpers
  include CsvHelper

  sidekiq_options lock: :until_executed,
                  lock_args_method: ->(args) { args.first ? [args.first] : args.last(2) },
                  on_conflict: :reject,
                  retry: false

  def perform(unit_role_id, start_date, end_date, timezone, user_id = nil, unit_id = nil)
    start_date = Date.parse(start_date) if start_date
    end_date   = Date.parse(end_date) if end_date
    logger.info "Starting tutor marking sessions csv download..."

    at(0)
    total(1)

    unit_role = if unit_role_id
                  UnitRole.find(unit_role_id)
                else
                  UnitRole.new(user: User.find(user_id), unit: Unit.find(unit_id))
                end
    csv = unit_role.get_marking_sessions_csv(start_date: start_date, end_date: end_date, timezone: timezone)

    store(result: csv)

    logger.info "Completed tutor marking sessions csv download!"
  rescue StandardError => e
    logger.error e
    raise e
  end
end
