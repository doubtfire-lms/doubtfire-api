require 'test_helper'
require 'tempfile'

class LatexHelperTest < ActiveSupport::TestCase
  def test_task_pdf_shows_the_truncation_notice_below_the_last_preview_page
    unit = FactoryBot.create(:unit, :single_student, task_count: 0)
    definition = FactoryBot.create(
      :task_definition, unit: unit, outcome_count: 0, upload_requirements: [
        { 'key' => 'file0', 'type' => 'document', 'name' => 'Report' },
        { 'key' => 'file1', 'type' => 'document', 'name' => 'Appendix' }
      ]
    )
    task = unit.active_projects.first.task_for_task_definition(definition)
    renderer = Task::TaskAppController.new
    renderer.init(task, false)
    renderer.files = [
      { type: 'document', latex_path: 'inputs/report.pdf' },
      { type: 'document', latex_path: 'inputs/appendix.pdf' }
    ]

    # Inspect the LaTeX sent to TeX Live without building a large PDF.
    view = renderer.view_context
    view.assign('doubtfire_product_name' => 'Example Campus')
    counts = { 'report.pdf' => 1234, 'appendix.pdf' => 100 }
    latex = FileHelper.stub(:pages_in_pdf, ->(path) { counts.fetch(File.basename(path)) }) do
      view.render(template: 'task/task_pdf', formats: [:pdf], layout: false)
    end

    cover, body = latex.split('\end{titlepage}')
    assert_not_includes cover, 'Preview truncated'
    assert_equal 100, body.scan('{inputs/report.pdf}').size
    assert_includes body, 'pages={99-99},fitpaper]{inputs/report.pdf}'
    assert_includes body, '\includegraphics[page=100,'
    assert_equal 1, body.scan('Preview truncated').size
    assert_includes body, 'This PDF shows the first 100 of 1234 pages.'
    assert_includes body, 'open the file viewer in Example Campus.'
    assert_operator body.rindex('{inputs/report.pdf}'), :<, body.index('Preview truncated')
    assert_operator body.index('Preview truncated'), :<, body.index('{inputs/appendix.pdf}')
    assert_equal 100, body.scan('{inputs/appendix.pdf}').size
    assert_includes body, 'pages={100-100},fitpaper]{inputs/appendix.pdf}'
    preamble = view.content_for(:preamble_newpax)
    assert_not_includes preamble, 'inputs/report'
    assert_includes preamble, 'inputs/appendix'
  end

  def test_staged_inputs_are_copies_and_are_removed_after_rendering
    source = Tempfile.new(['latex-source-', '.pdf'])
    source.binmode
    source.write('original student file')
    source.flush

    work_id = "latex-staging-test-#{SecureRandom.hex(8)}"
    renderer = Object.new.extend(LatexHelper)
    renderer.instance_variable_set(:@work_id, work_id)
    renderer.define_singleton_method(:render_to_string) { |**_options| 'rendered PDF' }
    latex_env = ENV.values_at('LATEX_CONTAINER_NAME', 'LATEX_BUILD_PATH')
    ENV['LATEX_CONTAINER_NAME'] ||= 'test-texlive'
    ENV['LATEX_BUILD_PATH'] ||= '/test/latex_build.sh'

    staged_path = nil
    result = renderer.generate_pdf(template: 'unused') do
      relative_path = renderer.stage_latex_file(source.path)
      staged_path = renderer.latex_host_path(relative_path)
      assert_kind_of String, staged_path
      assert_equal 'original student file', File.binread(staged_path)
      File.binwrite(staged_path, 'changed copy')
      assert_equal 'original student file', File.binread(source.path)
    end

    assert_equal 'rendered PDF', result
    assert_not File.exist?(staged_path)
    assert_equal 'original student file', File.binread(source.path)

    renderer.define_singleton_method(:render_to_string) { |**_options| raise 'render failed' }
    assert_raises(RuntimeError) do
      renderer.generate_pdf(template: 'unused') do
        staged_path = renderer.latex_host_path(renderer.stage_latex_file(source.path))
      end
    end
    assert_not File.exist?(staged_path)
    assert_equal 'original student file', File.binread(source.path)
  ensure
    if latex_env
      ENV['LATEX_CONTAINER_NAME'], ENV['LATEX_BUILD_PATH'] = latex_env
    end
    source&.close!
    FileUtils.rm_rf(Rails.root.join('tmp', 'rails-latex', work_id)) if work_id
  end
end
