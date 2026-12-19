require 'test_helper'
require 'pdf-reader'

class TaskCodeSubmissionTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::TestFileHelper
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def test_ipynb_to_pdf
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Task with ipynb',
                              description: 'Code task',
                              weighting: 4,
                              target_grade: 0,
                              start_date: unit.start_date + 1.week,
                              target_date: unit.start_date + 2.weeks,
                              abbreviation: 'TaskPdfWithIpynb',
                              restrict_status_updates: false,
                              upload_requirements: [{ "key" => 'file0', "name" => 'A notebook', "type" => 'code' }],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!

    project = unit.active_projects.first
    add_auth_header_for user: unit.main_convenor_user

    task = submit_and_generate_pdf(project, td, 'vectorial_graph.ipynb')
    reader = PDF::Reader.new(task.final_pdf_path)

    # Markdown math is no longer rendered (texMathDollars is off to block TeX injection), so it shows as literal text
    assert reader.pages.last.text.include?('BMI: $\text{bmi}='), reader.pages.last.text

    # # Test if latex math was rendered properly
    # # PDF-reader incorrectly parses "weight (kg) / height (m)^2" as "weight (2g) / height (m)", misplacing the ^2
    # # Detecting "height" and "weight" confirms correct LaTeX rendering
    # assert reader.pages.last.text.include?("BMI: bmi ="), reader.pages.last.text
    # assert reader.pages.last.text.include?("weight")
    # assert reader.pages.last.text.include?("height (m)")

    # ensure the notice is not included when the notebook doesn't have long lines source code cells
    # and no errors
    reader.pages.each do |page|
      assert_not page.text.include? 'The rest of this line has been truncated by the system to improve readability.'
      assert_not page.text.include?('ERROR when parsing'), page.text
    end

    # test an image pasted into a Markdown cell and stored in the notebook's
    # attachments MIME bundle
    task = submit_and_generate_pdf(project, td, 'embedded_markdown_image.ipynb')
    reader = PDF::Reader.new(task.final_pdf_path)
    reader.pages.each do |page|
      assert_not page.text.include?('ERROR when parsing'), page.text
      assert_not page.text.include?('Image attachment unavailable'), page.text
    end

    # test line wrapping in jupynotex
    task = submit_and_generate_pdf(project, td, 'long.ipynb')
    reader = PDF::Reader.new(task.final_pdf_path)
    assert reader.pages[1].text.gsub(/\s+/, " ").include? "[The rest of this line has been truncated by the system to improve readability.]"

    # test excessive long raw data
    task = submit_and_generate_pdf(project, td, 'many_lines.ipynb')
    reader = PDF::Reader.new(task.final_pdf_path)

    assert_equal 4, reader.pages.count

    task = submit_and_generate_pdf(project, td, 'inline_lt.ipynb')
    path = task.zip_file_path_for_done_task

    td.destroy
    assert_not File.exist? path
    unit.destroy!
  end

  def test_code_submission_with_long_lines
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    td = TaskDefinition.new({
                              unit_id: unit.id,
                              tutorial_stream: unit.tutorial_streams.first,
                              name: 'Task with super ling lines in code submission',
                              description: 'Code task',
                              weighting: 4,
                              target_grade: 0,
                              start_date: unit.start_date + 1.week,
                              target_date: unit.start_date + 2.weeks,
                              abbreviation: 'Long',
                              restrict_status_updates: false,
                              upload_requirements: [{ "key" => 'file0', "name" => 'long.py', "type" => 'code' }],
                              plagiarism_warn_pct: 0.8,
                              is_graded: false,
                              max_quality_pts: 0
                            })
    td.save!

    project = unit.active_projects.first
    add_auth_header_for user: unit.main_convenor_user

    task = submit_and_generate_pdf(project, td, 'long.py')
    reader = PDF::Reader.new(task.final_pdf_path)
    assert reader.pages[1].text.include? "This file has additional line breaks applied"

    # submit a normal file and ensure the notice is not included in the PDF
    task = submit_and_generate_pdf(project, td, 'normal.py')
    path = task.zip_file_path_for_done_task
    reader = PDF::Reader.new(task.final_pdf_path)
    assert_not reader.pages[1].text.include? "This file has additional line breaks applied"

    td.destroy
    assert_not File.exist? path
    unit.destroy!
  end
end
