class AcceptSubmissionJob
  include Sidekiq::Job
  include LogHelper

  class SubmissionFilesNotVisible < StandardError; end

  SUBMISSION_VISIBILITY_RETRIES = 12
  SUBMISSION_VISIBILITY_RETRY_SECONDS = 5

  sidekiq_options queue: 'default',
                  lock: :until_executed,
                  lock_args_method: ->(args) { [args.first] },
                  on_conflict: :reject,
                  retry: SUBMISSION_VISIBILITY_RETRIES

  sidekiq_retry_in do |_count, exception|
    SUBMISSION_VISIBILITY_RETRY_SECONDS if exception.is_a?(SubmissionFilesNotVisible)
  end

  sidekiq_retries_exhausted do |job, exception|
    task_id = job['args'].first
    message = "Submission files for task #{task_id} remained invisible after #{SUBMISSION_VISIBILITY_RETRIES} retries"
    Sidekiq.logger.error "#{message}: #{exception.message}"

    if Doubtfire::Application.config.email_errors_to.present?
      begin
        ErrorLogMailer.error_message('Accept Submission', message, exception).deliver_now
      rescue StandardError => e
        Sidekiq.logger.error "Failed to email submission visibility error for task #{task_id}: #{e.message}"
      end
    end

    Sentry.capture_exception(exception, extra: { task_id: task_id }) if defined?(Sentry)
  end

  def perform(task_id, user_id, accepted_tii_eula, test_submission)
    begin
      task = Task.find(task_id)
      user = User.find(user_id)
    rescue StandardError => e
      logger.error e
      return
    end

    logger.info "Accepting submission for task #{task.id} by user #{user.id}"
    ensure_submission_files_visible!(task)
    # Keep the module placement available until processing and any history work finish.
    history_pending = task.module_task_id.present? || task.module_source?
    SubmissionHistory.mark_pending(task) if history_pending

    begin
      # Convert submission to PDF
      raise "Failed to convert submission to PDF for task #{task.id}" unless task.convert_submission_to_pdf(log_to_stdout: true, defer_completion: true)
    rescue StandardError => e
      logger.error e

      task.finish_submission_processing(success: false)
      Notification.create_pdf_failure(task)
      if NotificationSetting.for(task.project.student).delivers?(task.unit, 'pdf_generation_failed', :email)
        begin
          PortfolioEvidenceMailer.task_pdf_failed(task.project, [task]).deliver_now
        rescue StandardError => mail_error
          logger.error "Failed to send task pdf failed email for project #{task.project.id}!\n#{mail_error.message}"
        end
      end

      begin
        # Notify system admin
        if defined?(Sentry)
          Sentry.capture_exception(
            e,
            extra: {
              task_id: task.id,
              task_definition_abbreviation: task.task_definition.abbreviation,
              latex_log_message: e.respond_to?(:log_message) ? e.log_message.to_s.last(5000) : nil
            }
          )
        end
        mail = ErrorLogMailer.error_message('Accept Submission', "Failed to convert submission to PDF for task #{task.log_details}", e)
        mail.presence&.deliver
      rescue StandardError => e
        logger.error "Failed to send error log to admin"
      end

      return
    end

    Notification.resolve_task_kinds(task, 'pdf_generation_failed')

    # Mark this task for moderation
    tutor_user = task.project.tutor_for(task.task_definition)
    if tutor_user && !test_submission
      tutor = task.unit.unit_role_for(tutor_user)
      if tutor&.should_moderate_task?(task)
        logger.info "Marking task #{task.id} for moderation (project #{task.project.id})"
        task.mark_as_moderated
      end
    end

    # When converted, we can now send documents to turn it in for checking
    if TurnItIn.enabled? && !test_submission
      task.send_documents_to_tii(user, accepted_tii_eula: accepted_tii_eula)
    end

    if SubmissionHistory.enabled_requirements(task).any?
      submission_timestamp = Time.now.utc.to_i
      history_pending = true
      SubmissionHistory.mark_pending(task)
      history_queued = CreateSubmissionHistoryJob.perform_async(task.id, submission_timestamp, test_submission)
      raise 'CreateSubmissionHistoryJob was not enqueued' unless history_queued
    elsif task.overseer_enabled? || test_submission
      logger.error "Overseer assessment was not performed because task definition #{task.task_definition.id} has no submission history files configured"
    end

    task.finish_submission_processing(success: true)
  rescue SubmissionFilesNotVisible => e
    logger.warn e.message
    raise
  rescue StandardError => e # to raise error message to avoid unnecessary retry
    # Leave interrupted submissions in in_process for maintenance.
    logger.error "AcceptSubmissionJob failed for task #{task_id}: #{e.class}: #{e.message}"
    if defined?(Sentry)
      Sentry.capture_exception(
        e,
        extra: {
          task_id: task&.id,
          task_definition_abbreviation: task&.task_definition&.abbreviation
        }
      )
    end
  ensure
    SubmissionHistory.clear_pending(task) if history_pending && !history_queued
  end

  def ensure_submission_files_visible!(task)
    source_dir = File.join(Doubtfire::Application.config.student_work_dir, 'new', task.id.to_s)
    files = Dir.children(source_dir).select do |name|
      name.match?(/\A\d{3}-(?:cover|document|code|image|zip|archive)/) && File.file?(File.join(source_dir, name))
    end
    expected = task.task_definition.number_of_uploaded_files

    if files.length != expected
      raise SubmissionFilesNotVisible, "Submission files for task #{task.id} are not all visible (#{files.length}/#{expected})"
    end

    logger.info "New submission files for task #{task.id} are visible to Sidekiq"
  rescue Errno::ENOENT
    raise SubmissionFilesNotVisible, "Submission folder for task #{task.id} is not yet visible to Sidekiq"
  end
end
