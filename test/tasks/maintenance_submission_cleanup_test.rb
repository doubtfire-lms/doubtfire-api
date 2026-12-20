require 'test_helper'
require 'rake'
require 'tmpdir'

class MaintenanceSubmissionCleanupTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('maintenance:cleanup')
    @original_student_work_dir = Doubtfire::Application.config.student_work_dir
    @work_dir = Dir.mktmpdir('submission-cleanup')
    Doubtfire::Application.config.student_work_dir = @work_dir

    @task = FactoryBot.create(:task, task_status: TaskStatus.ready_for_feedback, file_uploaded_at: 30.minutes.ago)
    File.write(File.join(@task.student_work_dir(:new), '000-code.rb'), 'puts 42')
    assert @task.move_files_to_in_process
    @folder = @task.student_work_dir(:in_process, false)
    @input = File.join(@folder, '000-code.rb')
    @archive = @task.zip_file_path_for_done_task
    @pdf = @task.final_pdf_path
    FileUtils.cp(Rails.root.join('test_files/submissions/valid.pdf'), @pdf)
    FileUtils.touch([@input, @archive], mtime: 25.minutes.ago.to_time)
    FileUtils.touch(@pdf, mtime: 20.minutes.ago.to_time)
    # Partial deletion can update the directory timestamp after PDF generation.
    FileUtils.touch(@folder, mtime: 15.minutes.ago.to_time)
  end

  teardown do
    Doubtfire::Application.config.student_work_dir = @original_student_work_dir
    FileUtils.remove_entry(@work_dir)
  end

  def test_clears_only_the_stale_folder_when_the_latest_submission_has_a_valid_pdf
    log = StringIO.new
    @task.stub(:logger, Logger.new(log)) do
      FileUtils.stub(:remove_entry, ->(_path) { raise Errno::EACCES }) { @task.clear_in_process }
    end
    assert_includes log.string, "Error clearing in process directory for task #{@task.id}"
    assert File.exist?(@input)

    assert_no_emails do
      assert_no_difference ['TaskComment.count', 'Notification.count'] do
        run_submission_cleanup
      end
    end

    assert_not Dir.exist?(@folder)
    assert @task.reload.ready_for_feedback?
    assert @task.has_pdf
    assert @task.has_done_file?
  end

  def test_rejects_a_previous_pdf_even_if_no_inputs_remain_in_the_folder
    FileUtils.rm(@input)
    FileUtils.touch([@archive, @folder], mtime: 15.minutes.ago.to_time)

    assert_resubmission_requested
  end

  def test_requires_a_strictly_newer_pdf
    FileUtils.touch(@pdf, mtime: File.mtime(@archive))

    assert_resubmission_requested
  end

  def test_rejects_a_pdf_without_the_submission_archive
    FileUtils.rm(@archive)

    assert_resubmission_requested
  end

  def test_checks_the_newest_input_even_when_the_folder_itself_is_older
    FileUtils.touch(@input, mtime: 12.minutes.ago.to_time)

    assert_resubmission_requested
  end

  def test_rejects_a_pdf_older_than_the_recorded_upload
    @task.update!(file_uploaded_at: 18.minutes.ago)

    assert_resubmission_requested
  end

  def test_rejects_a_truncated_pdf_even_when_it_is_newer
    File.binwrite(@pdf, '%PDF-1.4 incomplete')

    assert_resubmission_requested
  end

  def test_keeps_the_existing_failure_path_when_the_pdf_is_missing
    FileUtils.rm(@pdf)

    assert_resubmission_requested
  end

  def test_main_convenor_requests_resubmission_when_the_tutor_is_missing
    @task.project.stub(:tutor_for, nil) { mark_task_for_resubmission(@task) }

    assert @task.reload.fix_and_resubmit?
    assert @task.comments.exists?(content_type: 'text', user: @task.unit.main_convenor_user)
  end

  def test_leaves_the_task_alone_if_a_worker_finishes_during_the_scan
    FileUtils.rm(@pdf)
    finished_workers = lambda do
      FileUtils.remove_entry(@folder)
      []
    end
    run_submission_cleanup(workers: finished_workers)

    assert_not Dir.exist?(@folder)
    assert @task.reload.ready_for_feedback?
    assert_empty @task.comments
  end

  def test_retries_failed_removal_without_asking_for_an_impossible_resubmission
    FileUtils.rm(@pdf)
    FileUtils.stub(:remove_entry, ->(_path) { raise Errno::EACCES }) do
      assert_no_emails { run_submission_cleanup }
    end
    assert @task.reload.ready_for_feedback?
    assert File.exist?(@input)

    assert_resubmission_requested
  end

  def test_skips_pending_uploads_and_running_or_queued_jobs
    payload = Sidekiq.dump_json('class' => 'AcceptSubmissionJob', 'args' => [@task.id])
    work = Sidekiq::Work.new('process', 'thread', 'payload' => payload)
    run_submission_cleanup(workers: [[work.process_id, work.thread_id, work]])
    assert File.exist?(@input)

    run_submission_cleanup(queue: [work.job])
    assert File.exist?(@input)

    pending = File.join(@task.student_work_dir(:new), '000-code.rb')
    File.write(pending, 'puts 43')
    run_submission_cleanup
    assert File.exist?(@input)
    assert File.exist?(pending)
    assert @task.reload.ready_for_feedback?
  end

  def test_a_queued_placement_protects_the_shared_module_folder
    placement = create_module_placement
    folder = placement.student_work_dir(:in_process)
    FileUtils.touch(folder, mtime: 15.minutes.ago.to_time)
    job = Struct.new(:klass, :args).new('AcceptSubmissionJob', [placement.id])

    run_submission_cleanup(queue: [job])

    assert Dir.exist?(folder)
  end

  def test_failed_module_submission_uses_the_teaching_unit_convenor_without_a_tutorial
    placement = create_module_placement
    folder = placement.student_work_dir(:in_process)
    FileUtils.touch(folder, mtime: 15.minutes.ago.to_time)
    assert_nil placement.module_task.tutor
    assert_nil placement.project.tutorial_for(placement.task_definition)

    run_submission_cleanup

    assert_not Dir.exist?(folder)
    assert placement.reload.fix_and_resubmit?
    assert placement.module_task.fix_and_resubmit?
    assert placement.all_comments.exists?(content_type: 'text', user: placement.unit.main_convenor_user)
    assert Notification.exists?(task: placement, kind: 'pdf_generation_failed')
  end

  private

  def create_module_placement
    unit = Unit.create!(learning_module: true, active: false, name: 'Astronomy', code: 'AST', description: 'Astronomy')
    source = unit.task_definitions.create!(name: 'Orbits', abbreviation: 'ORB1', upload_requirements: [])
    settings = { target_grade: 0, weighting: 1, start_date: Date.current, target_date: Date.current + 1.week }
    definition = ModuleTaskPlacement.add!(unit: @task.unit, definition: source, settings: settings)
    @task.project.task_for_task_definition(definition)
  end

  def run_submission_cleanup(workers: [], queue: [])
    Sidekiq::WorkSet.stub(:new, workers) do
      Sidekiq::Queue.stub(:new, queue) { clear_abandoned_submissions! }
    end
  end

  def assert_resubmission_requested
    run_submission_cleanup

    assert_not Dir.exist?(@folder)
    assert @task.reload.fix_and_resubmit?
    assert @task.comments.exists?(content_type: 'text')
    assert Notification.exists?(task: @task, kind: 'pdf_generation_failed')
  end
end
