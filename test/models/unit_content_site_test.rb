require 'test_helper'

class UnitContentSiteTest < ActiveSupport::TestCase
  def test_content_version_includes_the_archive_and_rewrite_version
    Tempfile.create(['unit-content-version', '.zip']) do |archive|
      write_zip(archive.path, 'index.html' => '<html><head></head><body>Content</body></html>')

      site = create_site(archive.path)

      archive_hash = Digest::SHA256.file(archive.path).hexdigest
      expected_version = Digest::SHA256.hexdigest(
        "#{UnitContentSite::CONTENT_REWRITE_VERSION}:#{archive_hash}:"
      )

      assert_equal expected_version, site.content_version
    end
  end

  def test_root_change_updates_content_version
    Tempfile.create(['unit-content-version', '.zip']) do |archive|
      write_zip(
        archive.path,
        'site/index.html' => '<html><head></head><body>Content</body></html>'
      )

      site = create_site(archive.path)
      original_version = site.content_version
      site.update!(root_dir: '/site')

      assert_not_equal original_version, site.content_version
    end
  end

  def test_extraction_rewrites_root_relative_links_to_versioned_site_urls
    Tempfile.create(['unit-content-version', '.zip']) do |archive|
      write_zip(
        archive.path,
        'index.html' => <<~HTML,
          <html><head></head><body>
            <a href="/Course Worksheet.docx">Download</a>
          </body></html>
        HTML
        'Course Worksheet.docx' => 'worksheet'
      )

      site = create_site(archive.path)
      site.extract_for_serving!

      rewritten_html = File.read(File.join(site.served_dir, 'index.html'))
      assert_includes rewritten_html, "/files/v/#{site.content_version}/"
      assert_includes rewritten_html,
                      "/files/v/#{site.content_version}/Course%20Worksheet.docx"
    end
  end

  def test_replacing_an_archive_updates_the_content_version_and_served_files
    Dir.mktmpdir('unit-content-storage') do |storage_dir|
      Tempfile.create(['original-content', '.zip']) do |original_archive|
        Tempfile.create(['replacement-content', '.zip']) do |replacement_archive|
          write_zip(original_archive.path, 'content.txt' => 'Original content')
          write_zip(replacement_archive.path, 'content.txt' => 'Replacement content')

          unit = FactoryBot.create(:unit, with_students: false, stream_count: 0)
          site = nil

          UnitContentSite.stub(:archive_dir_for, storage_dir) do
            site = UnitContentSite.store_upload!(
              unit,
              { filename: 'content.zip', tempfile: original_archive }
            )
            original_version = site.content_version

            site.replace_upload!(
              { filename: 'content.zip', tempfile: replacement_archive }
            )

            assert_not_equal original_version, site.content_version
            assert_equal 'Replacement content', File.read(File.join(site.served_dir, 'content.txt'))
          end
        ensure
          site&.destroy!
        end
      end
    end
  end

  def test_file_checks_extracted_files_when_served
    Tempfile.create(['unit-content-files', '.zip']) do |archive|
      write_zip(
        archive.path,
        'site/index.html' => '<html><head></head><body>Content</body></html>',
        'site/docs/guide.pdf' => 'guide',
        'site/.DS_Store' => 'ignored'
      )

      site = create_site(archive.path)
      site.update!(root_dir: '/site')
      site.extract_for_serving!

      assert site.file?('/docs/guide.pdf')
      assert site.file?('index.html')
      assert_not site.file?('/docs')
      assert_not site.file?('/.DS_Store')
      assert_not site.file?('/docs/../index.html')
      assert_not site.file?('/missing.pdf')
    ensure
      FileUtils.rm_rf(site.served_dir) if site
    end
  end

  def test_file_falls_back_to_archive_when_not_extracted
    Tempfile.create(['unit-content-files', '.zip']) do |archive|
      write_zip(archive.path, 'site/docs/guide.pdf' => 'guide')

      site = create_site(archive.path)
      site.update!(root_dir: '/site')
      FileUtils.rm_rf(site.served_dir)

      assert site.file?('/docs/guide.pdf')
      assert_not site.file?('/missing.pdf')
    end
  end

  def test_published_resources_remain_available_without_the_original_archive
    Dir.mktmpdir('published-site') do |dir|
      path = File.join(dir, 'site.zip')
      write_zip(path, 'course/data/map.csv' => 'x,y', 'unused.txt' => 'not published')
      site = create_site(path)
      site.update!(root_dir: '/course')
      site.extract_for_serving!
      File.delete(path)
      outside = File.join(dir, 'outside.csv')
      File.write(outside, 'private')
      File.symlink(outside, File.join(site.served_dir, 'external.csv'))

      assert_equal ['/course'], site.root_dir_options
      assert_equal ['/data/map.csv'], site.file_paths
      resource = site.extract_file('/data/map.csv')
      assert_equal 'map.csv', resource[:filename]
      assert_equal 'x,y', File.read(resource[:path])
      assert_nil site.extract_file('/data')
      assert_nil site.extract_file('/../../outside.csv')
      assert_nil site.extract_file('/external.csv')
    end
  end

  def test_module_code_change_keeps_the_published_site_available
    Dir.mktmpdir('module-site-storage') do |storage_dir|
      Tempfile.create(['module-site', '.zip']) do |archive|
        write_zip(archive.path, 'tasks/mt-04/index.html' => '<p>Rebasing</p>')

        Doubtfire::Application.config.stub(:student_work_dir, storage_dir) do
          unit = Unit.create!(name: 'Git Basics', code: 'GIT01', description: 'Git practice', learning_module: true, active: false)
          site = UnitContentSite.store_upload!(unit, { filename: 'content.zip', tempfile: archive })
          original_url = site.public_files_path

          unit.update!(code: 'GIT02')

          site.reload
          assert_equal UnitContentSite.archive_dir_for(unit), File.dirname(site.archive_path)
          assert File.file?(site.archive_path)
          assert_equal original_url, site.public_files_path
          assert_includes File.read(site.served_file_path('/tasks/mt-04')), 'Rebasing'
        end
      end
    end
  end

  private

  def create_site(archive_path)
    unit = FactoryBot.create(:unit, with_students: false, stream_count: 0)
    unit.unit_content_sites.create!(
      name: 'Content',
      original_filename: 'content.zip',
      archive_path: archive_path,
      root_dir: '/'
    )
  end

  def write_zip(path, entries)
    Zip::File.open(path, create: true) do |zip|
      entries.each do |entry_name, contents|
        zip.get_output_stream(entry_name) { |stream| stream.write(contents) }
      end
    end
  end
end
