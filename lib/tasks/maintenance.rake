require_all 'lib/helpers'
require 'sidekiq/api'

# rubocop:disable Metrics/BlockLength
namespace :maintenance do
  def sidekiq_job_present_in_workers_or_default_queue?(&matcher)
    Sidekiq::WorkSet.new.each do |_process_id, _thread_id, work|
      job = work.job
      return true if matcher.call(job.klass, job.args)
    end

    # The submission jobs checked here all run on the default queue.
    Sidekiq::Queue.new("default").each do |job|
      return true if matcher.call(job.klass, job.args)
    end

    false
  end

  def accept_submission_job_present?(task)
    # A module placement queues its own ID but processes files under the shared task ID.
    task_ids = [task.id]
    task_ids.concat(task.module_placements.ids) if task.module_source?

    sidekiq_job_present_in_workers_or_default_queue? do |job_class, job_args|
      job_class == 'AcceptSubmissionJob' && task_ids.include?(job_args.first.to_i)
    end
  end

  def accept_overseer_job_matches_assessment?(job_class, job_args, overseer_assessment_id)
    job_class == 'AcceptOverseerJob' && job_args.last.to_i == overseer_assessment_id
  end

  def accept_overseer_job_present?(overseer_assessment_id)
    sidekiq_job_present_in_workers_or_default_queue? do |job_class, job_args|
      accept_overseer_job_matches_assessment?(job_class, job_args, overseer_assessment_id)
    end
  end

  def create_submission_history_job_present?(task_id)
    sidekiq_job_present_in_workers_or_default_queue? do |job_class, job_args|
      job_class == 'CreateSubmissionHistoryJob' && job_args.first.to_i == task_id
    end
  end

  def notify_failed_submission(task, message)
    Notification.create_pdf_failure(task)

    if NotificationSetting.for(task.project.student).delivers?(task.unit, 'pdf_generation_failed', :email)
      begin
        PortfolioEvidenceMailer.task_pdf_failed(task.project, [task]).deliver_now
      rescue StandardError => e
        Rails.logger.error "Failed to send task pdf failed email for project #{task.project.id}!\n#{e.message}"
      end
    end

    if defined?(Sentry)
      Sentry.capture_message(
        "Cleared abandoned in-process submission for task #{task.id}",
        level: :info,
        extra: {
          task_id: task.id,
          task_definition: task.task_definition.abbreviation,
          username: task.project.user.username,
          detail: message
        }
      )
    end

    begin
      exception = StandardError.new(message)
      mail = ErrorLogMailer.error_message('Accept Submission Cleanup', message, exception)
      mail.deliver_now
    rescue StandardError => e
      Rails.logger.error "Failed to send error log to admin for task #{task.id}!\n#{e.message}"
    end
  end

  def mark_task_for_resubmission(task)
    tutor = task.tutor || task.unit.main_convenor&.user

    task.trigger_transition(trigger: 'fix', by_user: tutor)
    task.add_text_comment(
      tutor,
      "**Automated Comment**: Something went wrong with compiling your submission. Please resubmit the task.",
      attention_audience: :student
    )
  rescue StandardError => e
    Rails.logger.error "Failed to move task #{task.id} to fix and add automated comment!\n#{e.message}"
  end

  def mark_task_for_overseer_resubmission(task)
    tutor = task.project.tutor_for(task.task_definition)

    task.trigger_transition(trigger: 'fix', by_user: tutor)
    task.add_text_comment(
      tutor,
      "**Automated Comment**: Something went wrong while running the automated tests for this submission. Please resubmit the task.",
      attention_audience: :student
    )
  rescue StandardError => e
    Rails.logger.error "Failed to move task #{task.id} to fix and add Overseer automated comment!\n#{e.message}"
  end

  def submission_pdf_problem(task, task_path)
    # A previous submission's PDF can survive a failed conversion. The done archive
    # is written before conversion and survives even a partially cleared folder.
    pdf = task.final_pdf_path(ignore_portfolio_evidence: true)
    return 'The submission PDF is missing or empty.' unless pdf && File.file?(pdf) && File.size?(pdf)

    archive = task.zip_file_path_for_done_task
    return 'The submission archive is missing or empty.' unless File.file?(archive) && File.size?(archive)

    latest_input = [task.file_uploaded_at, File.mtime(archive)].compact.max
    Dir.each_child(task_path) do |name|
      latest_input = [latest_input, File.mtime(File.join(task_path, name))].max
    end
    generated_at = File.mtime(pdf)
    if generated_at <= latest_input
      return "The PDF (#{generated_at.iso8601(6)}) is not newer than the latest submission input (#{latest_input.iso8601(6)})."
    end

    'The submission PDF is invalid.' unless FileHelper.validate_pdf(pdf)[:valid]
  end

  def clear_abandoned_submissions!
    in_process_path = FileHelper.student_work_dir(:in_process)
    return unless Dir.exist?(in_process_path)

    abandoned_submission_timeout = 10.minutes
    stale_before = abandoned_submission_timeout.ago

    Dir.foreach(in_process_path) do |entry|
      next unless entry.match?(/\A\d+\z/)

      task_path = File.join(in_process_path, entry)
      next unless File.directory?(task_path)
      next unless File.mtime(task_path) < stale_before

      task = Task.includes(project: [:user, :unit]).find_by(id: entry.to_i)
      next if task.nil?

      if task.folder_exists_in_new? || accept_submission_job_present?(task)
        Rails.logger.info "Skipping abandoned submission cleanup for task #{task.id} because submission files or a job are still pending"
        next
      end

      problem = submission_pdf_problem(task, task_path)
      # Keep a new upload from starting between cleanup and the status change.
      cleared = (task.submission_lock_target || task).with_lock do
        next false unless File.mtime(task_path) < stale_before

        # The shared module stores the files, but staff and notifications belong to a teaching unit.
        if problem && task.module_source?
          task = StudentLearningModules.new(task.student).comment_task(task) || task
        end

        # Remove only the folder we inspected and surface any deletion error.
        FileUtils.remove_entry(task_path)
        mark_task_for_resubmission(task) if problem
        true
      end
      next unless cleared

      unless problem
        Rails.logger.info "Cleared stale in-process folder for task #{task.id} with a valid, up-to-date submission PDF. Task status unchanged."
        next
      end

      message = "Abandoned in-process submission detected for task #{task.log_details}. #{problem} " \
                "The in-process folder was older than #{abandoned_submission_timeout / 1.minute} minutes with no running or queued AcceptSubmissionJob. " \
                'The folder has been cleared and the task requires resubmission.'
      Rails.logger.error message
      notify_failed_submission(task, message)
    rescue Errno::ENOENT
      # A worker can finish between the directory scan and the freshness check.
      next
    rescue SystemCallError => e
      Rails.logger.error "Failed to clean up in-process submission for task #{entry}. Will retry on the next cleanup. #{e.message}"
    end
  end

  def clear_abandoned_overseer_assessments!
    abandoned_assessment_timeout = 10.minutes
    stale_before = abandoned_assessment_timeout.ago

    OverseerAssessment
      .pre_queued
      .includes(task: [{ project: :user }])
      .where('created_at < ?', stale_before)
      .find_each do |assessment|
      if accept_overseer_job_present?(assessment.id)
        Rails.logger.info "Skipping abandoned OverseerAssessment cleanup for assessment #{assessment.id} because AcceptOverseerJob is still running or queued"
        next
      end

      task = assessment.task
      message = "Abandoned OverseerAssessment detected for task #{task.log_details}. Assessment #{assessment.id} remained pre_queued for more than #{abandoned_assessment_timeout / 1.minute} minutes with no running or queued AcceptOverseerJob and has been marked failed."
      Rails.logger.error message

      assessment.update!(status: :failed)
      mark_task_for_overseer_resubmission(task)

      if defined?(Sentry)
        Sentry.capture_message(
          "Marked stale OverseerAssessment failed for task #{task.id}",
          level: :warning,
          extra: {
            task_id: task.id,
            overseer_assessment_id: assessment.id,
            task_definition: task.task_definition.abbreviation,
            username: task.project.user.username,
            detail: message
          }
        )
      end
    end
  end

  def clear_abandoned_submission_history_markers!
    stale_before = 10.minutes.ago
    marker_pattern = File.join(FileHelper.root_submission_history_dir, '**', 'pending', '*', 'submission-history')

    Dir.glob(marker_pattern).each do |marker_path|
      begin
        marker_mtime = File.mtime(marker_path)
      rescue Errno::ENOENT
        next
      end
      next unless marker_mtime < stale_before

      task_id = File.basename(File.dirname(marker_path)).to_i
      next if create_submission_history_job_present?(task_id)

      Rails.logger.error "Clearing abandoned submission history marker for task #{task_id}"
      FileUtils.rm_f(marker_path)
    end
  end

  desc 'Email the error-report recipient when the plagiarism check marker has been stale for three days'
  task alert_stale_plagiarism_marker: :environment do
    marker_path = File.join(Doubtfire::Application.config.student_work_dir, 'rake.plagiarism.running')
    next unless File.file?(marker_path)

    modified_at = File.mtime(marker_path)
    next unless modified_at < 3.days.ago

    message = "The plagiarism check marker at #{marker_path} has been present since #{modified_at.iso8601}. " \
              'Scheduled plagiarism checks skip while it exists. Confirm no scan is running before removing it.'
    Rails.logger.error(message)

    mail = ErrorLogMailer.error_message('Plagiarism checks blocked', message, StandardError.new('Stale plagiarism check marker'))
    mail.presence&.deliver
  end

  desc 'Cleanup temporary files'
  task cleanup: [:environment] do
    path = FileHelper.tmp_file_dir

    if Rails.env.development?
      time_offset = 1.minute
    else
      time_offset = 3.hours
    end

    Dir.foreach(path) do |item|
      fname = "#{path}#{item}"
      next if File.directory?(fname)

      if File.mtime(fname) < DateTime.now - time_offset
        begin
          File.delete(fname)
        rescue
          puts "Failed to remove temporary file: #{fname}"
        end
      end
    end

    # Destroy old marking sessions that have less than 1 minute duration
    MarkingSession
      .where("end_time IS NOT NULL AND end_time < ?", 24.hours.ago)
      .where("TIMESTAMPDIFF(SECOND, start_time, end_time) <= ?", 60)
      .find_each(&:destroy!)

    AuthToken.destroy_old_tokens
    BatchFeedbackUpload.remove_expired
    clear_abandoned_submissions!
    clear_abandoned_submission_history_markers!
    clear_abandoned_overseer_assessments!
  end

  desc 'Clear abandoned in-process submission folders and notify affected users'
  task clear_abandoned_submissions: [:environment] do
    clear_abandoned_submissions!
  end

  desc 'Clear abandoned pre-queued Overseer assessments and request resubmission'
  task clear_abandoned_overseer_assessments: [:environment] do
    clear_abandoned_overseer_assessments!
  end

  desc 'Clear stale submission history markers with no queued or running job'
  task clear_abandoned_submission_history_markers: [:environment] do
    clear_abandoned_submission_history_markers!
  end

  desc 'Remove PDFs from old submissions and archive units'
  task archive_submissions: [:environment] do
    archive_period = Doubtfire::Application.config.unit_archive_after_period
    # Next returns from rake tasks
    next if archive_period <= 1.year

    units = Unit.where(archived: false).where('end_date < :archive_before', archive_before: DateTime.now - archive_period)
    unit_ids = units.pluck(:id)

    loop do
      puts "Are you happy to archive the following units?"
      units.find_each do |unit|
        puts("#{unit.id}: #{unit.detailed_name}") if unit_ids.include?(unit.id)
      end

      puts "Please enter any unit IDs you would like to remove from the list, separated by commas"
      response = $stdin.gets.chomp
      break if response.blank?
      unit_ids_to_exclude = response.split(',').map(&:to_i)

      unit_ids = unit_ids.excluding(unit_ids_to_exclude)

      break if unit_ids.empty?
    end

    # Next returns from rake tasks
    next if unit_ids.empty?

    puts "Proceed? (Yes/No): "
    response = $stdin.gets.chomp
    next unless response == 'Yes'

    Unit.where(id: unit_ids).preload(projects: [:user, { tasks: :task_definition }]).find_each do |unit|
      unit.archive_submissions($stdout)
      unit.update(archived: true)
    end

    puts "Removing old portfolio PDFs"
    `find #{FileHelper.root_portfolio_dir} -name "*pdf.old" -exec rm {} \;`
  end
end
# rubocop:enable Metrics/BlockLength
