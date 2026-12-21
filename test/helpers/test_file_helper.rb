require 'test_helper'

module TestHelpers
  #
  # Test files and submission helpers
  #
  module TestFileHelper
    module_function

    def test_file_path(filename)
      Rails.root.join('test_files', filename)
    end

    def with_files(files, hash)
      files.each_with_index do |file, idx|
        hash[:"file#{idx}"] = Rack::Test::UploadedFile.new(Rails.root.join(file[:path]), file[:type])
      end
      hash
    end

    def with_file(path, type, hash)
      with_files([{ path: path, type: type }], hash)
    end

    # Keep the submission archive, state changes and cleanup while skipping LaTeX.
    def with_stubbed_submission_pdf
      renderer = Task::TaskAppController.new
      # Match rails-latex's File.read so the submission writer preserves the PDF bytes.
      pdf = File.read(test_file_path('submissions/valid.pdf'))
      renderer.stub(:make_pdf, pdf) do
        Task::TaskAppController.stub(:new, renderer) { yield }
      end
    end

    def with_inline_submission_and_stubbed_pdf(&block)
      with_stubbed_submission_pdf { Sidekiq.testing!(:inline, &block) }
    end

    def finish_submission_with_fixture_pdf(task)
      with_stubbed_submission_pdf { task.convert_submission_to_pdf(log_to_stdout: false) }
    end

    def create_fixture_portfolio(project)
      FileUtils.cp(test_file_path('submissions/valid.pdf'), project.portfolio_path)
      project.update!(portfolio_production_date: Time.current, compile_portfolio: false)
    end

    def submit_and_generate_pdf(project, task_definition, filename)
      data = with_file("test_files/submissions/#{filename}", 'application/json', trigger: 'ready_for_feedback')
      Sidekiq.testing!(:inline) do
        post "/api/projects/#{project.id}/task_def_id/#{task_definition.id}/submission", data
      end
      assert_equal 201, last_response.status, last_response_body

      task = project.task_for_task_definition(task_definition)
      # A failed conversion can leave the previous submission's PDF on disk.
      assert_not task.fix_and_resubmit?, "Conversion failed for #{filename}"
      assert task.has_done_file?, "Missing submission archive for #{filename}"
      assert task.has_pdf, "Submission processing did not finish with a PDF for #{filename}"
      task
    end

    def upload_file_csv(path)
      Rack::Test::UploadedFile.new(Rails.root.join(path))
    end

    def upload_file(path, type)
      Rack::Test::UploadedFile.new(Rails.root.join(path), type)
    end
  end
end
