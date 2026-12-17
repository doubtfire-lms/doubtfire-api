require 'test_helper'

module TestHelpers
  #
  # JSON Helpers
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

    # Exercise the submission job and its locks without running LaTeX for non-rendering tests.
    def with_inline_submission_and_stubbed_pdf(&block)
      renderer = Task::TaskAppController.new
      # Match rails-latex's File.read so the submission writer preserves the PDF bytes.
      pdf = File.read(test_file_path('submissions/valid.pdf'))
      renderer.stub(:make_pdf, pdf) do
        Task::TaskAppController.stub(:new, renderer) do
          Sidekiq.testing!(:inline, &block)
        end
      end
    end

    def upload_file_csv(path)
      Rack::Test::UploadedFile.new(Rails.root.join(path))
    end

    def upload_file(path, type)
      Rack::Test::UploadedFile.new(Rails.root.join(path), type)
    end
  end
end
