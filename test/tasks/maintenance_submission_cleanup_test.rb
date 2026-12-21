require 'test_helper'
require 'rake'
require 'tmpdir'

class MaintenanceSubmissionCleanupTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('maintenance:cleanup')
    @original_dir = Doubtfire::Application.config.student_work_dir
    @dir = Dir.mktmpdir('submission-cleanup')
    Doubtfire::Application.config.student_work_dir = @dir
    @task = FactoryBot.create(:task, task_status: TaskStatus.ready_for_feedback, file_uploaded_at: 30.minutes.ago)
  end

  teardown do
    Doubtfire::Application.config.student_work_dir = @original_dir
    FileUtils.remove_entry(@dir)
  end

  def test_rejected_history_job_requires_resubmission_even_with_a_valid_pdf
    @task.task_definition.update!(upload_requirements: [@task.upload_requirements.first.merge('submission_history' => true)])
    File.write(File.join(@task.student_work_dir(:new), '000-code.rb'), 'puts 42')
    TestHelpers::TestFileHelper.with_inline_submission_and_stubbed_pdf do
      CreateSubmissionHistoryJob.stub(:perform_async, nil) do
        AcceptSubmissionJob.new.perform(@task.id, @task.student.id, false, true)
      end
    end
    assert File.file?(@task.final_pdf_path)
    assert_not SubmissionHistory.pending?(@task)
    folder = @task.student_work_dir(:in_process, false)
    assert Dir.exist?(folder)
    FileUtils.touch(folder, mtime: 15.minutes.ago.to_time)

    run_cleanup

    assert_not Dir.exist?(folder)
    assert @task.reload.fix_and_resubmit?
    assert_equal %w[SystemComment TaskStatusComment], @task.comments.where(source: 'submission_timeout').order(:id).pluck(:type)
    assert_equal ['pdf_generation_failed'], Notification.where(task: @task, recipient: @task.student).unread.pluck(:kind)
  end

  def test_failed_deletion_of_completed_work_only_retries_deletion
    FileUtils.touch(@task.student_work_dir(:in_process), mtime: 15.minutes.ago.to_time)
    FileUtils.stub(:remove_entry, ->(*) { raise Errno::EACCES }) { @task.clear_in_process }
    assert_not @task.processing_pdf?

    run_cleanup

    assert Dir.empty?(FileHelper.student_work_dir(:in_process))
    assert @task.reload.ready_for_feedback?
    assert_empty @task.comments
  end

  def test_shared_folder_is_protected_until_the_placement_job_is_gone
    unit = Unit.create!(learning_module: true, active: false, name: 'Astronomy', code: 'AST', description: 'Astronomy')
    source = unit.task_definitions.create!(name: 'Orbits', abbreviation: 'ORB1', upload_requirements: [])
    settings = { target_grade: 0, weighting: 1, start_date: Date.current, target_date: Date.current + 1.week }
    definition = ModuleTaskPlacement.add!(unit: @task.unit, definition: source, settings: settings)
    placement = @task.project.task_for_task_definition(definition)
    folder = placement.student_work_dir(:in_process)
    FileUtils.touch(folder, mtime: 15.minutes.ago.to_time)

    run_cleanup([Struct.new(:klass, :args).new('AcceptSubmissionJob', [placement.id])])
    assert Dir.exist?(folder)
    run_cleanup
    assert placement.reload.fix_and_resubmit?
    assert placement.local_comments.exists?(content_type: 'text', user: User.system, source: 'submission_timeout')
  end

  private

  def run_cleanup(queue = [])
    Sidekiq::WorkSet.stub(:new, []) do
      Sidekiq::Queue.stub(:new, queue) { clear_abandoned_submissions! }
    end
  end
end
