require 'test_helper'

class UnitContentsApiTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include TestHelpers::AuthHelper
  include TestHelpers::JsonHelper

  def app
    Rails.application
  end

  def setup
    @unit = FactoryBot.create(:unit, with_students: false, stream_count: 0)
    @archive = Tempfile.new(['unit-content-download', '.zip'])
    write_zip(@archive.path, 'index.html' => '<h1>Unit content</h1>', 'data/map.csv' => 'x,y')
    @site = @unit.unit_content_sites.create!(
      name: 'Course site',
      original_filename: 'course site.zip',
      archive_path: @archive.path,
      root_dir: '/'
    )
  end

  def teardown
    @archive.close
    super
  end

  def test_convenor_can_download_content_site_archive
    add_auth_header_for(user: @unit.main_convenor_user)

    get "/api/units/#{@unit.id}/content/sites/#{@site.id}/archive"

    assert_equal 200, last_response.status
    assert_equal 'application/zip', last_response.content_type
    assert_equal 'attachment; filename="course_site.zip"', last_response.headers['Content-Disposition']
    assert_equal File.binread(@archive.path), last_response.body
  end

  def test_content_site_response_includes_the_cache_version
    add_auth_header_for(user: @unit.main_convenor_user)

    get "/api/units/#{@unit.id}/content/sites"

    assert_equal 200, last_response.status
    assert_equal @site.content_version, JSON.parse(last_response.body).first['content_version']
  end

  def test_student_cannot_download_content_site_archive
    student = FactoryBot.create(:user, :student)
    @unit.enrol_student(student, nil)
    add_auth_header_for(user: student)

    get "/api/units/#{@unit.id}/content/sites/#{@site.id}/archive"

    assert_equal 403, last_response.status
  end

  def test_task_links_override_uploads_independently_and_preserve_other_content
    task, other = @unit.task_definitions.order(:id)
    @unit.unit_content_links.create!(unit_content_site: @site, context_type: 'grade', context_key: 'pass', route: '/overview')
    @unit.unit_content_links.create!(unit_content_site: @site, context_type: 'task_definition', context_key: other.abbreviation, route: '/other')
    add_auth_header_for(user: @unit.main_convenor_user)
    url = "/api/units/#{@unit.id}/task_definitions/#{task.id}"
    sheet = { context_type: 'task_definition', unit_content_site_id: @site.id, route: 'charts/' }
    resource = { context_type: 'task_definition_resource', unit_content_site_id: @site.id, route: '/data/map.csv' }

    Dir.mktmpdir('task-uploads') do |dir|
      FileHelper.stub(:task_file_dir_for_unit, "#{dir}/") do
        File.write(task.task_sheet, 'original sheet')
        write_zip(task.task_resources, 'notes.txt' => 'original notes')
        put_json url, { task_def: { content_links: [sheet, resource] } }

        assert_equal 200, last_response.status, last_response.body
        assert_equal '/charts', last_response_body.dig('content_link', 'route')
        assert_equal '/data/map.csv', last_response_body.dig('task_resource_link', 'route')
        assert last_response_body['has_task_sheet']
        assert last_response_body['has_uploaded_task_resources']

        put_json url, { task_def: { content_links: [sheet.merge(unit_content_site_id: nil)] } }
        assert_equal 200, last_response.status, last_response.body
        assert_nil last_response_body.fetch('content_link')
        assert_equal '/data/map.csv', last_response_body.dig('task_resource_link', 'route')
        assert_equal 'original sheet', File.read(task.task_sheet)

        put_json url, { task_def: { content_links: [resource.merge(unit_content_site_id: nil)] } }
        assert_equal 200, last_response.status, last_response.body
        assert_nil last_response_body.fetch('task_resource_link')
        assert last_response_body['has_task_resources']
        assert_equal 'original notes', task.read_file_from_resources('notes.txt')
        assert_equal %w[/other /overview], @unit.unit_content_links.order(:route).pluck(:route)
      end
    end
  end

  def test_invalid_resource_rolls_back_the_task_and_sheet_changes
    task = @unit.task_definitions.first
    original_name = task.name
    add_auth_header_for(user: @unit.main_convenor_user)
    links = [
      { context_type: 'task_definition', unit_content_site_id: @site.id, route: '/guide' },
      { context_type: 'task_definition_resource', unit_content_site_id: @site.id, route: '/missing.csv' }
    ]

    put_json "/api/units/#{@unit.id}/task_definitions/#{task.id}", { task_def: { name: 'Draw a map', content_links: links } }

    assert_equal 400, last_response.status, last_response.body
    assert_equal original_name, task.reload.name
    assert_empty @unit.unit_content_links.reload
  end

  def test_task_links_use_the_saved_abbreviation_on_creation_and_rename
    add_auth_header_for(user: @unit.main_convenor_user)
    url = "/api/units/#{@unit.id}/task_definitions"
    sheet = { context_type: 'task_definition', unit_content_site_id: @site.id, route: '/charts' }
    attributes = {
      abbreviation: 'MAP', name: 'Chart a trail', description: 'Read a map',
      start_date: @unit.start_date, target_date: @unit.start_date + 1.week, target_grade: 0, weighting: 1,
      restrict_status_updates: false, plagiarism_warn_pct: 80, is_graded: false, max_quality_pts: 0, content_links: [sheet]
    }

    post_json url, { task_def: attributes }
    assert_equal 201, last_response.status, last_response.body
    assert_equal 'MAP', last_response_body.dig('content_link', 'context_key')

    put_json "#{url}/#{last_response_body['id']}", { task_def: { abbreviation: 'TRAIL', content_links: [sheet.merge(route: '/trails')] } }
    assert_equal 200, last_response.status, last_response.body
    assert_equal 'TRAIL', last_response_body.dig('content_link', 'context_key')
    assert_equal '/trails', @unit.unit_content_links.reload.sole.route
  end

  def test_task_links_cannot_target_another_unit_or_a_grade
    unit = FactoryBot.create(:unit, with_students: false, task_count: 1)
    add_auth_header_for(user: unit.main_convenor_user)
    url = "/api/units/#{unit.id}/task_definitions/#{unit.task_definitions.first.id}"
    link = { context_type: 'task_definition', unit_content_site_id: @site.id, route: '/guide' }

    put_json url, { task_def: { content_links: [link] } }
    assert_equal 404, last_response.status, last_response.body
    put_json url, { task_def: { content_links: [link.merge(context_type: 'grade')] } }
    assert_equal 400, last_response.status, last_response.body
    assert_empty unit.unit_content_links.reload
  end

  private

  def write_zip(path, entries)
    Zip::File.open(path, create: true) do |zip|
      entries.each do |entry_name, contents|
        zip.get_output_stream(entry_name) { |stream| stream.write(contents) }
      end
    end
  end
end
