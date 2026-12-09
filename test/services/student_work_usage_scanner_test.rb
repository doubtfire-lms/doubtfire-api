# frozen_string_literal: true

require 'test_helper'
require 'fileutils'
require 'tmpdir'

class StudentWorkUsageScannerTest < ActiveSupport::TestCase
  def test_scan_classifies_stored_files_without_opening_submission_archives
    Dir.mktmpdir('student-work-usage') do |root|
      write_file(root, 'FIT1000-20/student/pdf/T1-1.pdf', 'task pdf')
      zip_path = write_file(root, 'FIT1000-20/student/done/1.zip', 'submitted document.pdf')
      write_file(root, 'portfolio/FIT1000-20/student/student-portfolio.pdf', 'portfolio')
      write_file(root, 'portfolio/FIT1000-20/student/student-portfolio.pdf.old', 'backup')
      write_file(root, 'archive/FIT1000-20/student/comment/1.pdf', 'comment')
      write_file(root, 'FIT1000-20/content_sites/served/1/index.html', 'site')

      Doubtfire::Application.config.stub(:archive_dir, File.join(root, 'archive')) do
        usage = StudentWorkUsageScanner.new(root: root).scan

        assert_operator usage[:categories]['task_pdfs'], :>, 0
        assert_operator usage[:categories]['completed_submissions'], :>=, File.lstat(zip_path).blocks * 512
        assert_operator usage[:categories]['portfolio_pdfs'], :>, 0
        assert_operator usage[:categories]['portfolio_backups'], :>, 0
        assert_operator usage[:categories]['comment_attachments'], :>, 0
        assert_operator usage[:categories]['unit_content_sites'], :>, 0
        assert_equal 6, usage[:fileCount]
        assert_equal 6, usage[:currentFileCount]
        assert_equal 0, usage[:checkpointBytes]
        assert_equal usage[:usedBytes], usage[:categories].values.sum
        assert_equal usage[:usedBytes], usage[:fileTypes].values.sum
      end
    end
  end

  def test_unit_scan_includes_archived_paths_without_scanning_other_units
    Dir.mktmpdir('student-work-usage') do |root|
      write_file(root, 'FIT1000-20/student/done/1.zip', 'current')
      write_file(root, 'archive/portfolio/FIT1000-20/student/student-portfolio.pdf', 'archived')
      write_file(root, 'FIT1000-21/student/done/2.zip', 'other unit')
      unit = Struct.new(:code, :id).new('FIT1000', 20)

      Doubtfire::Application.config.stub(:student_work_dir, root) do
        Doubtfire::Application.config.stub(:archive_dir, File.join(root, 'archive')) do
          usage = StudentWorkUsageScanner.for_unit(unit).scan

          assert_equal 2, usage[:fileCount]
          assert_operator usage[:categories]['completed_submissions'], :>, 0
          assert_operator usage[:categories]['portfolio_pdfs'], :>, 0
        end
      end
    end
  end

  def test_scan_separates_turnitin_pdfs_from_other_plagiarism_files
    Dir.mktmpdir('student-work-usage') do |root|
      active_pdf = write_file(root, 'FIT1000-20/student/plagarism/1/9-tii.pdf', 'turnitin pdf')
      archived_pdf = write_file(root, 'archive/FIT1000-20/student/plagarism/2/10-tii.pdf', 'archived turnitin pdf')
      html = write_file(root, 'FIT1000-20/student/plagarism/1/link_2.html', 'similarity link')

      Doubtfire::Application.config.stub(:archive_dir, File.join(root, 'archive')) do
        usage = StudentWorkUsageScanner.new(root: root).scan

        expected_pdf_bytes = [active_pdf, archived_pdf].sum { |path| File.lstat(path).blocks * 512 }
        assert_equal expected_pdf_bytes, usage[:categories]['tii_pdfs']
        assert_operator usage[:categories]['other'], :>=, File.lstat(html).blocks * 512
        assert_equal usage[:usedBytes], usage[:categories].values.sum
      end
    end
  end

  def test_scan_keeps_checkpoint_copies_out_of_current_file_breakdowns
    Dir.mktmpdir('student-work-usage') do |root|
      current_pdf = write_file(root, 'FIT1000-20/student/pdf/T1-1.pdf', 'current pdf' * 1024)
      checkpoint_zip = write_file(root, '.ckpt_2026-12-01/FIT1000-20/student/done/1.zip', 'old submission')
      linked_pdf = File.join(root, '.ckpt_2026-12-01/FIT1000-20/student/pdf/T1-1.pdf')
      FileUtils.mkdir_p(File.dirname(linked_pdf))
      File.link(current_pdf, linked_pdf)

      usage = StudentWorkUsageScanner.new(root: root).scan

      assert_operator usage[:categories]['task_pdfs'], :>=, File.lstat(current_pdf).blocks * 512
      assert_operator usage[:checkpointBytes], :>=, File.lstat(checkpoint_zip).blocks * 512
      assert_equal 1, usage[:currentFileCount]
      assert_equal 1, usage[:checkpointFileCount]
      assert_equal usage[:currentBytes], usage[:categories].values.sum
      assert_equal usage[:currentBytes], usage[:fileTypes].values.sum
      assert_equal usage[:usedBytes], usage[:currentBytes] + usage[:checkpointBytes]
    end
  end

  private

  def write_file(root, relative_path, contents)
    path = File.join(root, relative_path)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, contents)
    path
  end
end
