# frozen_string_literal: true

require 'English'
require 'zip'
require 'tmpdir'
require 'open3'
require 'shellwords'
require 'pdf-reader'
require 'zlib'
require 'rubygems/package'

module FileHelper
  extend LogHelper
  extend TimeoutHelper
  extend MimeCheckHelpers

  ZIP_NESTED_ARCHIVE_EXTENSIONS = %w[
    .7z .bz2 .ear .gz .jar .rar .tar .tar.bz2 .tar.gz .tar.xz .tbz .tbz2 .tgz .txz .war .xz .zip
  ].freeze
  WORD_DOCUMENT_EXTENSION = '.docx'
  WORD_DOCUMENT_MIME_TYPE = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
  COMPOUND_FILE_SIGNATURE = "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1".b.freeze
  WORD_DOCUMENT_ENCRYPTION_STREAM_NAMES = %w[EncryptedPackage EncryptionInfo].map do |name|
    name.encode(Encoding::UTF_16LE).b.freeze
  end.freeze

  class DocumentConversionError < StandardError; end

  def known_extension?(extn)
    allow_extensions = %w(pdf ps docx csv xls xlsx pas cpp c cs csv h hpp java py js html coffee scss yaml yml xml json ts r rb rmd rnw rhtml rpres tex vb sql txt md jack hack asm hdl tst out cmp vm sh bat dat ipynb css png bmp tiff tif jpeg jpg gif zip gz tgz tar wav ogg mp3 mp4 webm aac pcm aiff flac wma alac pml vue)

    # Allow empty or nil extensions for blobs otherwise check that it matches the allowed list
    extn.blank? || allow_extensions.include?(extn)
  end

  #
  # Test if a file should be accepted based on an expected kind
  # - file is passed the file uploaded to Doubtfire (a hash with all relevant data about the file)
  #
  def accept_file(file, name, kind)
    word_document = kind == 'document' && word_document?(file[:filename] || file['tempfile'].path)

    case kind
    when 'image'
      mime_allow_list = ['image/png', 'image/gif', 'image/bmp', 'image/tiff', 'image/jpeg', 'image/x-ms-bmp']
    when 'code'
      mime_allow_list = ['text/x-pascal', 'text/x-c', 'text/x-c++', 'application/csv', 'text/plain', 'text/', 'application/javascript', 'text/html',
                'text/css', 'text/x-ruby', 'text/coffeescript', 'text/x-scss', 'application/json', 'text/xml', 'application/xml',
                'text/x-yaml', 'application/xml', 'text/x-typescript', 'text/x-vhdl', 'text/x-asm', 'text/x-jack', 'application/x-httpd-php',
                'application/tst', 'text/x-cmp', 'text/x-vm', 'application/x-sh', 'application/x-bat', 'application/dat', 'application/x-wine-extension-ini']
    when 'document'
      mime_allow_list = if word_document
                          [WORD_DOCUMENT_MIME_TYPE]
                        else
                          ['application/pdf']
                        end
    when 'zip', 'archive'
      mime_allow_list = [
        'application/zip',
        'application/x-zip',
        'application/x-zip-compressed',
        'multipart/x-zip',
        'application/x-tar',
        'application/gzip',
        'application/x-gzip'
      ]
    when 'audio'
      mime_allow_list = ['audio/', 'video/webm', 'application/ogg', 'application/octet-stream']
    when 'comment_attachment'
      mime_allow_list = ['audio/', 'video/webm', 'application/ogg', 'image/', 'application/pdf', 'application/octet-stream']
    when 'video'
      mime_allow_list = ['video/mp4']
    else
      logger.error "Unknown type '#{kind}' provided for '#{name}'"
    end

    extension_check = FileHelper.known_extension?(File.extname(file[:filename].to_s).downcase[1..])
    unless extension_check
      msg = 'invalid file extension.'
      logger.debug 'File extension check failed'
      return {
        accepted: false,
        msg: msg
      }
    end

    if word_document && !word_document_conversion_configured?
      msg = 'Word documents are currently not supported. Please export your document to PDF.'
      logger.error 'Word document upload rejected because conversion is not configured'
      return {
        accepted: false,
        msg: msg
      }
    end

    if word_document && encrypted_word_document?(file['tempfile'].path)
      msg = 'Word document is encrypted or password protected. Remove the password protection and upload it again.'
      logger.debug 'Word document is encrypted or password protected'
      return {
        accepted: false,
        msg: msg
      }
    end

    mime_check = mime_in_list?(file['tempfile'].path, mime_allow_list)
    unless mime_check
      msg = 'invalid file MIME type, file is likely corrupted.'
      logger.debug 'File MIME check failed'
      return {
        accepted: false,
        msg: msg
      }
    end

    # Extra checks for PDF documents. DOCX files are converted and validated as
    # PDFs when the submission is processed asynchronously.
    if kind == 'document' && !word_document
      pdf_validation_result = validate_pdf(file['tempfile'].path)

      if pdf_validation_result[:encrypted]
        msg = 'PDF file is encrypted, encrypted files are not supported.'
        logger.debug 'PDF file is encrypted'
        return {
          accepted: false,
          msg: msg
        }
      end

      unless pdf_validation_result[:valid]
        msg = 'PDF file is corrupted.'
        logger.debug 'PDF file is corrupted'
        return {
          accepted: false,
          msg: msg
        }
      end
    end

    if %w[zip archive].include?(kind)
      zip_validation_result = validate_zip_upload(file['tempfile'].path, File.basename(file[:filename].to_s))

      unless zip_validation_result[:valid]
        logger.debug "Zip file is invalid: #{zip_validation_result[:msg]}"
        return {
          accepted: false,
          msg: zip_validation_result[:msg]
        }
      end
    end

    logger.debug 'Uploaded file is accepted'

    # All checks are done
    {
      accepted: true,
      msg: 'success'
    }
  end

  def word_document?(path)
    File.extname(path.to_s).casecmp(WORD_DOCUMENT_EXTENSION).zero?
  end

  def word_document_conversion_configured?
    config = Doubtfire::Application.config
    config.gotenberg_image.present? &&
      (config.gotenberg_workdir_volume_mount.present? || config.gotenberg_fallback_volume_container.present?)
  end

  # Password-protected OOXML files are stored in an OLE compound file rather
  # than the ZIP container used by normal DOCX files. Confirm the compound-file
  # signature and both encryption stream names to avoid treating any malformed
  # or incorrectly named DOCX as encrypted.
  def encrypted_word_document?(path)
    longest_stream_name = WORD_DOCUMENT_ENCRYPTION_STREAM_NAMES.map(&:bytesize).max
    matched_stream_names = Array.new(WORD_DOCUMENT_ENCRYPTION_STREAM_NAMES.length, false)

    File.open(path, 'rb') do |file|
      return false unless file.read(COMPOUND_FILE_SIGNATURE.bytesize) == COMPOUND_FILE_SIGNATURE

      buffer = ''.b
      while (chunk = file.read(16 * 1024))
        buffer << chunk
        WORD_DOCUMENT_ENCRYPTION_STREAM_NAMES.each_with_index do |stream_name, index|
          matched_stream_names[index] ||= buffer.include?(stream_name)
        end
        return true if matched_stream_names.all?

        buffer = buffer.byteslice(-(longest_stream_name - 1), longest_stream_name - 1) || ''.b
      end
    end

    false
  rescue Errno::ENOENT, Errno::EACCES, IOError
    false
  end

  def gotenberg_work_id(unit_code:, kind:, username:, label:)
    [Time.current.to_i, unit_code, kind, username, label, SecureRandom.hex(12)]
      .map { |part| part.to_s.gsub(/[^A-Za-z0-9_-]/, '_') }
      .join('-')
  end

  def convert_word_document_to_pdf(source_path, destination_path, work_id: SecureRandom.hex(12))
    work_id = work_id.to_s
    unless work_id.match?(/\A[A-Za-z0-9_-]+\z/)
      raise DocumentConversionError, 'Invalid Gotenberg work id.'
    end

    work_root = Rails.root.join("tmp/gotenberg")
    work_dir = work_root.join(work_id)
    input_path = work_dir.join('input.docx')
    output_path = work_dir.join('output.pdf')

    FileUtils.mkdir_p(work_dir)
    FileUtils.chmod(0o777, work_dir)
    FileUtils.cp(source_path, input_path)
    # Uploaded tempfiles can be 0600; Gotenberg reads this copy as a different user.
    FileUtils.chmod(0o644, input_path)

    stdout, stderr, status = run_word_document_conversion(work_id)
    unless status.success?
      details = [stdout, stderr].compact.join("\n").strip.first(1_000)
      message = "Word document conversion failed with exit status #{status.exitstatus}."
      message = "#{message} #{details}" if details.present?
      raise DocumentConversionError, message
    end

    unless File.exist?(output_path) && validate_pdf(output_path)[:valid]
      raise DocumentConversionError, 'Gotenberg did not produce a valid PDF for the Word document.'
    end

    FileUtils.mv(output_path, destination_path)
    destination_path
  rescue SystemCallError => e
    raise DocumentConversionError, "Word document conversion failed: #{e.message}"
  ensure
    FileUtils.rm_rf(work_dir) if defined?(work_dir) && work_dir
  end

  def run_word_document_conversion(work_id)
    Open3.capture3(*word_document_conversion_command(work_id))
  end

  def word_document_conversion_command(work_id)
    config = Doubtfire::Application.config
    raise DocumentConversionError, 'GOTENBERG_IMAGE is not configured.' if config.gotenberg_image.blank?

    timeout_seconds = config.word_document_conversion_timeout_seconds.to_i
    timeout_seconds = 120 unless timeout_seconds.positive?

    [
      'docker', 'run', '--rm',
      '--cpus', '1',
      '--network', 'none',
      *gotenberg_volume_arguments(work_id),
      '--name', "gotenberg-word-#{work_id}",
      '--env', "WORD_DOCUMENT_CONVERSION_TIMEOUT_SECONDS=#{timeout_seconds}",
      '--entrypoint', config.word_document_build_path,
      config.gotenberg_image,
      work_id
    ]
  end

  def gotenberg_volume_arguments(work_id)
    config = Doubtfire::Application.config
    mount = config.gotenberg_workdir_volume_mount

    if mount.present?
      host_work_dir = File.join(mount, work_id)
      container_work_dir = "/workdir/gotenberg/#{work_id}"
      ['--volume', "#{host_work_dir}:#{container_work_dir}"]
    elsif config.gotenberg_fallback_volume_container.present?
      ['--volumes-from', config.gotenberg_fallback_volume_container]
    else
      raise DocumentConversionError,
            'Set GOTENBERG_WORKDIR_VOLUME_MOUNT or GOTENBERG_FALLBACK_VOLUME_CONTAINER.'
    end
  end

  #
  # Sanitize the passed in paths, and ensure each part is valid
  # Will kill things like ../ etc or spaces in paths
  #
  def sanitized_path(*paths)
    safe_paths = paths.map do |path_name|
      path_name.strip.tap do |name|
        # Finally, replace all non alphanumeric, underscore
        # or periods with underscore
        name.gsub! /[^\w\-()]/, '_'
      end
    end

    File.join(safe_paths)
  end

  #
  # Sanitize the passed in filename -- should not include any path details
  #
  def sanitized_filename(filename)
    filename.strip.tap do |name|
      # NOTE: File.basename doesn't work right with Windows paths on Unix
      # get only the filename, not the whole path
      name.sub! /\A.*(\\|\/)/, ''
      # Finally, replace all non alphanumeric, underscore
      # or periods with underscore
      name.gsub! /[^\w\.\-]/, '_'
    end
  end

  def task_file_dir_for_unit(unit, create = true)
    dst = unit_work_root(unit) << 'TaskFiles/'

    FileUtils.mkdir_p dst if create && (!Dir.exist? dst)

    dst
  end

  def tmp_file_dir()
    file_server = Doubtfire::Application.config.student_work_dir
    dst = "#{file_server}/tmp/" # trust the server config and passed in type for paths
    FileUtils.mkdir_p dst

    dst
  end

  def tmp_file(filename)
    tmp_file_dir << sanitized_filename(filename)
  end

  def student_group_work_dir(type, group_submission, task = nil, create = false)
    return nil unless group_submission

    file_server = Doubtfire::Application.config.student_work_dir
    dst = "#{file_server}/" # trust the server config and passed in type for paths

    group = group_submission.group
    return nil unless group

    unit = group.unit

    if type == :pdf
      dst << sanitized_path("#{unit.code}-#{unit.id}", "Group-#{group.id}", type.to_s) << '/'
    elsif [:done, :plagarism].include? type
      dst << sanitized_path("#{unit.code}-#{unit.id}", "Group-#{group.id}", type.to_s, group_submission.id.to_s) << '/'
    else # new and in_process -- just have task id -- will link to group when done etc.
      # Add task id to dst if we want task
      raise 'Unable to locate file!' if task.nil?

      dst << "#{type}/#{task.id}/"
    end

    FileUtils.mkdir_p(dst) if create
    dst
  end

  def student_work_root
    Doubtfire::Application.config.student_work_dir
  end

  def archive_root
    Doubtfire::Application.config.archive_dir
  end

  # Get the path to the unit root - will take into consideration if archived
  #
  # @param [Unit] unit - the unit to get the root path for
  # @param [Boolean] archived - whether to use the archived property (true/false)
  #                             or force it to be the archived path (:force)
  def unit_work_root(unit, archived: true)
    dst = if (unit.archived && archived) || (archived == :force)
            "#{archive_root}/"
          else
            "#{student_work_root}/"
          end

    dst << sanitized_path("#{unit.code}-#{unit.id}") << '/'
  end

  def project_work_root(project, archived: true, username: nil)
    username = project.student.username.to_s if username.nil?
    unit_work_root(project.unit, archived: archived) << sanitized_path(username) << '/'
  end

  #
  # Generates a path for storing student work
  # type = [:new, :in_process, :done, :pdf, :plagarism]
  #
  def student_work_dir(type = nil, task = nil, create = true)
    if task && task.group_task? && type != :comment
      dst = student_group_work_dir type, task.group_submission, task
    elsif task&.module_task && [:done, :in_process, :pdf, :plagarism, :comment, :discussion].include?(type)
      file_server = Doubtfire::Application.config.student_work_dir
      identifier = task.module_task.storage_identifier
      dst = if type == :in_process
              "#{file_server}/in_process/#{identifier}/"
            else
              "#{file_server}/module_tasks/#{task.module_task.id}/#{type}/#{identifier}/"
            end
    else
      file_server = Doubtfire::Application.config.student_work_dir
      dst = "#{file_server}/" # trust the server config and passed in type for paths

      if !(type.nil? || task.nil?) # we have task and type
        if [:discussion, :pdf, :comment].include? type
          dst = project_work_root(task.project) << sanitized_path(type.to_s) << '/'
        elsif [:done, :plagarism].include? type
          dst = project_work_root(task.project) << sanitized_path(type.to_s, task.id.to_s) << '/'
        else # new and in_process -- just have task id
          # Add task id to dst if we want task
          dst << "#{type}/#{task.id}/"
        end
      elsif !type.nil? # have type but not task
        if [:in_process, :new].include? type
          dst << "#{type}/"
        else
          raise 'Error in request to student work directory'
        end
      end
    end

    # Create current dst directory should it not exist
    FileUtils.mkdir_p(dst) if create
    dst
  end

  def dir_for_unit_code_and_id(unit_code, unit_id, create: true, archived: false)
    dst = if archived
            "#{archive_root}/"
          else
            "#{student_work_root}/"
          end

    dst << sanitized_path("#{unit_code}-#{unit_id}")

    FileUtils.mkdir_p dst if create && !Dir.exist?(dst)

    dst
  end

  def unit_dir(unit, create: true, archived: true)
    dir_for_unit_code_and_id(unit.code, unit.id, create: create, archived: archived == :force || (archived && unit.archived))
  end

  def root_portfolio_dir(archived: false)
    file_server = if archived
                    archive_root
                  else
                    student_work_root
                  end

    "#{file_server}/portfolio/" # trust the server config and passed in type for paths
  end

  def unit_portfolio_dir(unit, create: true, archived: true)
    dst = if (unit.archived && archived) || (archived == :force)
            "#{archive_root}/portfolio/"
          else
            "#{student_work_root}/portfolio/"
          end

    dst << sanitized_path("#{unit.code}-#{unit.id}") << '/'

    # Create current dst directory should it not exist
    FileUtils.mkdir_p(dst) if create
    dst
  end

  def unit_analytics_dir(unit, create: true, archived: true)
    dst = unit_work_root(unit, archived: archived)
    dst << 'analytics/'

    FileUtils.mkdir_p(dst) if create
    dst
  end

  def unit_task_status_snapshot_path(unit, create: true, archived: true)
    analytics_dir = unit_analytics_dir(unit, create: create, archived: archived)
    FileUtils.mkdir_p(analytics_dir) if create
    File.join(analytics_dir, 'task-status-snapshots.zip')
  end

  # Aggregated stats for every snapshot, kept beside the zip so the analytics endpoint never
  # has to parse the CSVs. Disposable - it is rebuilt from the zip whenever it goes stale.
  # Gzipped because the stats repeat the same status keys per task, per tutorial, per campus.
  def unit_task_status_snapshot_stats_path(unit, create: true, archived: true)
    analytics_dir = unit_analytics_dir(unit, create: create, archived: archived)
    FileUtils.mkdir_p(analytics_dir) if create
    File.join(analytics_dir, 'task-status-snapshots.json.gz')
  end

  # What the stats file was built from, so its freshness can be checked without inflating it.
  def unit_task_status_snapshot_stats_meta_path(unit, create: true, archived: true)
    analytics_dir = unit_analytics_dir(unit, create: create, archived: archived)
    FileUtils.mkdir_p(analytics_dir) if create
    File.join(analytics_dir, 'task-status-snapshots.meta.json')
  end

  def snapshot_csv_filename(snapshot_timestamp)
    return nil if snapshot_timestamp.blank?
    "#{sanitized_filename(snapshot_timestamp.to_s)}.csv"
  end

  #
  # Generates a path for storing student portfolios
  #
  def student_portfolio_dir(unit, username, create: true, archived: true)
    dst = unit_portfolio_dir(unit, create: create, archived: archived)

    dst << sanitized_path(username.to_s)

    # Create current dst directory should it not exist
    FileUtils.mkdir_p(dst) if create
    dst
  end

  def student_portfolio_path(unit, username, create: true, archived: true)
    File.join(student_portfolio_dir(unit, username, create: create, archived: archived), FileHelper.sanitized_filename("#{username}-portfolio.pdf"))
  end

  def root_jplag_report_dir(archived: false)
    file_server = if archived
                    archive_root
                  else
                    student_work_root
                  end

    "#{file_server}/jplag/results/"
  end

  def unit_jplag_report_dir(unit, create: false, archived: true)
    dst = if (unit.archived && archived) || (archived == :force)
            File.join(root_jplag_report_dir(archived: true), sanitized_path("#{unit.code}-#{unit.id}"))
          else
            File.join(root_jplag_report_dir(archived: false), sanitized_path("#{unit.code}-#{unit.id}"))
          end

    FileUtils.mkdir_p dst if create
    "#{dst}/"
  end

  def task_jplag_report_dir(unit, create: false, archived: true)
    unit_jplag_report_dir(unit, create: create, archived: archived)
  end

  def task_jplag_report_path(unit, task)
    File.join(unit_jplag_report_dir(unit), FileHelper.sanitized_filename("#{task.abbreviation}-result.jplag"))
  end

  def comment_attachment_path(task_comment, attachment_extension)
    if task_comment.module_task
      file_server = Doubtfire::Application.config.student_work_dir
      dir = "#{file_server}/module_tasks/#{task_comment.module_task.id}/comments/"
      FileUtils.mkdir_p(dir)
      return File.join(dir, "#{task_comment.id}#{attachment_extension}")
    end

    "#{File.join(student_work_dir(:comment, task_comment.task), "#{task_comment.id.to_s}#{attachment_extension}")}"
  end

  def engagement_attachment_path(engagement, attachment_extension)
    dir = File.join(project_work_root(engagement.project), 'engagement')
    FileUtils.mkdir_p(dir)
    File.join(dir, "#{engagement.id}#{attachment_extension}")
  end

  def comment_prompt_path(task_comment, attachment_extension, count)
    "#{File.join(student_work_dir(:discussion, task_comment.task), "#{task_comment.id.to_s}_#{count.to_s}#{attachment_extension}")}"
  end

  def comment_reply_prompt_path(discussion_comment, attachment_extension)
    "#{File.join(student_work_dir(:discussion, discussion_comment.task), "#{discussion_comment.id.to_s}_reply#{attachment_extension}")}"
  end

  def compress_image_to_dest(source, dest, delete_frames = false)
    exec = "convert -quiet -define jpeg:size=2048x2048 \
            #{source.to_s.shellescape} \
            #{delete_frames ? '-delete 1--1' : ''} -auto-orient -strip -density 72 -quality 85% -resize 2048x2048\\> -resize 48x48\\< \
            #{dest.to_s.shellescape} >>/dev/null 2>>/dev/null"

    system_try_within 40, 'compressing image using convert', exec
  end

  def compress_pdf(path, max_size: 2_500_000, timeout_seconds: 30)
    return unless File.exist? path

    # trusting path... as it needs to be replaced
    # only compress things over max_size -- defaults to 2.5mb

    current_filesize = File.size?(path)
    if current_filesize < max_size
      logger.debug "PDF #{path} (#{current_filesize} bytes) is smaller than #{max_size}, skipping compression."
      return
    end

    begin
      FileUtils.mkdir_p(File.join(Dir.tmpdir, 'doubtfire', 'compress'))

      tmp_file = File.join(Dir.tmpdir, 'doubtfire', 'compress', "#{File.dirname(path).split(File::Separator).last}-file.pdf")

      # Pass 1 - qpdf
      logger.debug "Compressing PDF #{path} (#{current_filesize} bytes) using qpdf"
      exec = "qpdf --recompress-flate --object-streams=generate #{path.to_s.shellescape} #{tmp_file.shellescape} >>/dev/null 2>>/dev/null"
      did_compress = system_try_within timeout_seconds, 'compressing PDF using qpdf', exec

      if did_compress
        if File.exist?(tmp_file) && File.size?(tmp_file) < current_filesize
          FileUtils.mv tmp_file, path
        else
          FileUtils.rm_f tmp_file
        end
      end

      return did_compress if File.size?(path) < max_size

      # Pass 2 - ghostscript

      logger.debug "Compressing PDF #{path} (#{current_filesize} bytes) using gs"
      exec = "gs -sDEVICE=pdfwrite \
                 -dDetectDuplicateImages=true \
                 -dPDFSETTINGS=/printer \
                 -dNOPAUSE \
                 -dBATCH \
                 -dQUIET \
                 -sOutputFile=#{tmp_file.shellescape} \
                 #{path.to_s.shellescape} \
                 >>/dev/null 2>>/dev/null"

      # try with ghostscript
      did_compress = system_try_within timeout_seconds, 'compressing PDF using ghostscript', exec

      unless did_compress
        logger.error "Failed to compress PDF #{path} using convert. Cannot compress this PDF. Command was:\n\t#{exec}"
      end

      FileUtils.mv tmp_file, path if did_compress && File.size?(tmp_file) < current_filesize
    rescue => e
      logger.error "Failed to compress PDF #{path}. Rescued with error:\n\t#{e.message}"
    end

    FileUtils.rm_f tmp_file
  end

  def zip_path_safe?(path)
    return false if path.blank?

    clean_path = path.tr('\\', '/')
    return false if clean_path.start_with?('/') || clean_path.include?("\0")

    clean_path.sub!(%r{\A\./+}, '')
    clean_path.split('/').none? { |part| part.blank? || part == '.' || part == '..' }
  end

  def zip_entry_limit
    limit = Doubtfire::Application.config.zip_entry_limit.to_i
    limit.positive? ? limit : 1_000
  end

  def zip_compression_ratio_limit
    limit = Doubtfire::Application.config.zip_compression_ratio_limit.to_i
    limit.positive? ? limit : 100
  end

  def zip_uncompressed_size_multiplier
    multiplier = Doubtfire::Application.config.zip_uncompressed_size_multiplier.to_i
    multiplier.positive? ? multiplier : 10
  end

  def zip_nested_archive?(path)
    clean_path = path.to_s.downcase
    ZIP_NESTED_ARCHIVE_EXTENSIONS.any? { |extension| clean_path.end_with?(extension) }
  end

  def validate_zip_upload_entry!(name, size, zip_stats, _max_file_size, max_uncompressed_size)
    raise 'Zip contains a file with an unsafe path.' unless zip_path_safe?(name)
    raise 'Zip contains another archive file. Nested archives are not allowed.' if zip_nested_archive?(name)

    zip_stats[:entries] += 1
    zip_stats[:total_uncompressed_size] += size.to_i

    raise "Zip contains too many files. Limit is #{zip_entry_limit} files." if zip_stats[:entries] > zip_entry_limit
    # raise "Zip contains a file larger than the #{max_file_size / 1_000_000}MB file limit." if size.to_i > max_file_size
    if zip_stats[:total_uncompressed_size] > max_uncompressed_size
      raise "Zip expands beyond the #{max_uncompressed_size / 1_000_000}MB uncompressed size limit."
    end
  end

  def validate_zip_file(path, max_file_size, max_uncompressed_size)
    stats = { entries: 0, total_uncompressed_size: 0 }

    Zip::File.open(path) do |zip_file|
      zip_file.each do |entry|
        raise 'Encrypted zip entries are not supported.' if entry.respond_to?(:encrypted?) && entry.encrypted?
        raise 'Zip contains an unsupported link entry.' if entry.respond_to?(:ftype) && entry.ftype == :symlink
        next if entry.directory?

        validate_zip_upload_entry!(entry.name, entry.size, stats, max_file_size, max_uncompressed_size)
      end
    end

    stats
  end

  def validate_tar_file(io, max_file_size, max_uncompressed_size)
    stats = { entries: 0, total_uncompressed_size: 0 }

    Gem::Package::TarReader.new(io) do |tar|
      tar.each do |entry|
        next if entry.directory?
        raise 'Zip contains an unsupported non-file entry.' unless entry.file?

        validate_zip_upload_entry!(entry.full_name, entry.header.size, stats, max_file_size, max_uncompressed_size)
      end
    end

    stats
  end

  def validate_zip_upload(path, filename)
    max_file_size = Doubtfire::Application.config.max_file_size.to_i
    max_file_size = 10_000_000 if max_file_size <= 0
    max_uncompressed_size = max_file_size * zip_uncompressed_size_multiplier
    return { valid: false, msg: "Zip exceeds the #{max_file_size / 1_000_000}MB file limit." } if File.size(path) > max_file_size

    begin
      stats =
        if filename.downcase.end_with?('.zip')
          validate_zip_file(path, max_file_size, max_uncompressed_size)
        elsif filename.downcase.end_with?('.tar')
          File.open(path, 'rb') { |file| validate_tar_file(file, max_file_size, max_uncompressed_size) }
        elsif filename.downcase.end_with?('.tar.gz', '.tgz')
          Zlib::GzipReader.open(path) { |gzip| validate_tar_file(gzip, max_file_size, max_uncompressed_size) }
        else
          return { valid: false, msg: 'Unsupported zip format. Use .zip, .tar, .tar.gz, or .tgz.' }
        end

      return { valid: false, msg: 'Zip must contain at least one file.' } if stats[:entries].zero?

      compressed_size = [File.size(path), 1].max
      if stats[:total_uncompressed_size] / compressed_size > zip_compression_ratio_limit
        return { valid: false, msg: "Zip compression ratio is too high. Limit is #{zip_compression_ratio_limit}:1." }
      end

      { valid: true, msg: 'success' }
    rescue Zip::Error, Zlib::Error, Gem::Package::TarInvalidError, EOFError
      { valid: false, msg: 'Zip file is corrupted or not a supported zip.' }
    rescue StandardError => e
      { valid: false, msg: e.message }
    end
  end

  def zip_tree_add_path(tree, path)
    clean_path = path.to_s.tr('\\', '/').sub(%r{\A\./+}, '').sub(%r{/+\z}, '')
    return if clean_path.blank?

    parts = clean_path.split('/').reject(&:blank?)
    node = tree

    parts.each_with_index do |part, index|
      key = index == parts.length - 1 ? part : "#{part}/"
      node[key] ||= {}
      node = node[key]
    end
  end

  def zip_tree_walk(node, prefix = '', lines = [])
    sorted_entries = node.keys.sort_by { |key| [key.end_with?('/') ? 0 : 1, key.downcase] }

    sorted_entries.each_with_index do |name, index|
      last = index == sorted_entries.length - 1
      connector = '↳ '
      lines << "#{prefix}#{connector}#{name}"
      zip_tree_walk(node[name], "#{prefix}  ", lines) if node[name].any?
    end

    lines
  end

  def zip_file_tree(path, filename, display_limit: 200)
    tree = {}
    entries = 0

    read_entry = lambda do |entry_name|
      return unless zip_path_safe?(entry_name)

      entries += 1
      zip_tree_add_path(tree, entry_name)
    end

    if filename.downcase.end_with?('.zip')
      Zip::File.open(path) do |zip_file|
        zip_file.each do |entry|
          next if entry.directory?

          read_entry.call(entry.name)
        end
      end
    elsif filename.downcase.end_with?('.tar')
      File.open(path, 'rb') do |file|
        Gem::Package::TarReader.new(file) do |tar|
          tar.each do |entry|
            next if entry.directory?

            read_entry.call(entry.full_name)
          end
        end
      end
    elsif filename.downcase.end_with?('.tar.gz', '.tgz', '.gz')
      Zlib::GzipReader.open(path) do |gzip|
        Gem::Package::TarReader.new(gzip) do |tar|
          tar.each do |entry|
            next if entry.directory?

            read_entry.call(entry.full_name)
          end
        end
      end
    end

    all_lines = zip_tree_walk(tree)
    lines = all_lines.first(display_limit)
    { lines: lines, entries: entries, tree_lines: all_lines.length, truncated: all_lines.length > display_limit }
  rescue Zip::Error, Zlib::Error, Gem::Package::TarInvalidError, EOFError => e
    logger.debug "Could not read zip file tree for #{filename}: #{e.message}"
    { lines: [], entries: 0, truncated: false, error: true }
  rescue StandardError => e
    logger.debug "Could not read zip file tree for #{filename}: #{e.message}"
    { lines: [], entries: 0, truncated: false, error: true }
  end

  def pages_in_pdf(path)
    out_text, _error_text, _exit_status = Open3.capture3('qpdf', '--show-npages', path.to_s)
    out_text.to_i # will default to 0 if not a number
  rescue => e
    logger.error "Failed to run QPDF on #{path}. Rescued with error:\n\t#{e.message}"
    0
  end

  def qpdf(path)
    exec = "qpdf #{path.to_s.shellescape} --replace-input >>/dev/null 2>>/dev/null"
    logger.debug "Running QPDF on: #{path}"
    system_try_within 30, "Failed running QPDF on #{path}", exec
  rescue => e
    logger.error "Failed to run QPDF on #{path}. Rescued with error:\n\t#{e.message}"
  end

  #
  # Move files between stages - new -> in process -> done
  # Params:
  # - from path = copy from
  # - to path = destination
  # - retain_from = true if you want to keep from, otherwise it is deleted
  # - only_before = date for files to move (only if retain from is true)
  def move_files(from_path, to_path, retain_from = false, only_before = nil)
    FileUtils.mkdir_p(to_path)
    files = Dir.glob('*', base: from_path).map { |name| File.join(from_path, name) }.filter do |path|
      (!retain_from || only_before.nil? || File.ctime(path) < only_before) && (!block_given? || yield(path))
    end
    FileUtils.mv(files, to_path, force: true)

    begin
      # Remove from_path as files are now "in process" unless retained.
      FileUtils.rm_rf(from_path) unless retain_from
    rescue StandardError
      logger.warn "failed to rm #{from_path}"
    end
  end

  #
  # Tests if a PDF is valid / corrupt
  #
  def validate_pdf(filename)
    return { valid: false, encrypted: false } unless File.exist? filename
    begin
      reader = PDF::Reader.new(filename)
    rescue PDF::Reader::MalformedPDFError => e
      logger.error "Submitted PDF file #{filename} is invalid: #{e.message}"
      return { valid: false, encrypted: false }
    rescue PDF::Reader::EncryptedPDFError => e
      logger.error "Submitted PDF file #{filename} is encrypted: #{e.message}"
      return { valid: false, encrypted: true }
    end
    { valid: true, encrypted: false }
  end

  #
  # Copy a PDF into place
  #
  def copy_pdf(file, dest_path)
    if validate_pdf(file)[:valid]
      compress_pdf(file)
      FileUtils.cp file, dest_path
      true
    else
      false
    end
  end

  #
  # Read the file and return its contents as a string
  #
  def read_file_to_str(filename)
    result = ''
    f = File.open(filename, 'r')
    begin
      f.each_line do |line|
        result += line
      end
    ensure
      f.close unless f.nil?
    end
    result
  end

  def path_to_plagarism_html(similarity)
    to_dir = student_work_dir(:plagarism, similarity.task)

    File.join(to_dir, "link_#{similarity.other_task.id}.html")
  end

  #
  # Save the passed in html to a file.
  #
  def save_plagiarism_html(similarity, html)
    File.open(path_to_plagarism_html(similarity), 'w') do |out_file|
      out_file.puts html
    end
  end

  #
  # Delete the html for a plagarism link
  #
  def delete_plagarism_html(similarity)
    rm_file = path_to_plagarism_html(similarity)
    if File.exist? rm_file
      FileUtils.rm(rm_file)
      to_dir = student_work_dir(:plagarism, similarity.task)

      FileUtils.rm_rf(to_dir) if Dir[File.join(to_dir, '*.html')].count.zero?
    end

    self
  end

  def delete_group_submission(group_submission)
    pdf_file = PortfolioEvidence.final_pdf_path_for_group_submission(group_submission)
    logger.debug "Deleting group submission PDF file #{pdf_file}"
    FileUtils.rm_f pdf_file

    done_file = zip_file_path_for_group_done_task(group_submission)
    FileUtils.rm_f done_file
    self
  end

  def zip_file_path_for_group_done_task(group_submission)
    zip_file = "#{student_group_work_dir(:done, group_submission)[0..-2]}.zip"
  end

  def zip_file_path_for_done_task(task)
    zip_file = "#{student_work_dir(:done, task, false)[0..-2]}.zip"
  end

  def zip_file_path_for_discussion_prompts(task)
    zip_file = "#{student_work_dir(:discussion, task, false)[0..-2]}.zip"
  end

  #
  # Compress the done files for a student - includes cover page and work uploaded
  #
  def compress_done_files(task)
    task_dir = student_work_dir(:done, task, false)
    zip_file = zip_file_path_for_done_task(task)
    return if zip_file.nil? || (!Dir.exist? task_dir)

    FileUtils.rm_f(zip_file)

    input_files = Dir.entries(task_dir).select { |f| (f =~ /^\d{3}\.(cover|document|code|image)/).zero? }

    identifier = task.module_task ? task.module_task.storage_identifier : task.id.to_s
    Zip::File.open(zip_file, create: true) do |zip|
      zip.mkdir identifier
      input_files.each do |in_file|
        zip.add "#{identifier}/#{in_file}", "#{task_dir}#{in_file}"
      end
    end

    FileUtils.rm_rf(task_dir)
  end

  def write_entries_to_zip(entries, disk_root_path, zip_root_path, path, zip)
    entries.each do |e|
      # puts "Adding entry #{e}"
      file_path = path == '' ? e : File.join(path, e)
      zip_file_path = zip_root_path == '' ? file_path : File.join(zip_root_path, file_path)
      disk_file_path = File.join(disk_root_path, file_path)

      if File.directory? disk_file_path
        # puts "Making dir: #{zip_file_path} for #{disk_file_path}"
        zip.mkdir(zip_file_path)
        subdir = (Dir.entries(disk_file_path) - %w(. ..))
        # puts "subdir: #{subdir}"
        write_entries_to_zip(subdir, disk_root_path, zip_root_path, file_path, zip)
      else
        # puts "Adding file: #{disk_file_path} -- #{File.exist? disk_file_path}"
        zip.get_output_stream(zip_file_path) do |f|
          f.puts(File.binread(disk_file_path))
        end
      end
    end
  end

  def recursively_add_dir_to_zip(zip, dir, zip_root_path)
    entries = Dir.entries(dir) - %w(. ..)
    zip.mkdir(zip_root_path)
    write_entries_to_zip(entries, dir, zip_root_path, '', zip)
  end

  #
  # Extract the files from the zip file for this tasks, and replace in new so that it is created
  #
  def move_compressed_task_to_new(task)
    # student_work_dir(:new, task) # create task dir
    task.extract_file_from_done student_work_dir(:new), '*', lambda { |_task, to_path, name|
      if task.module_task
        name = name.sub(/\A#{Regexp.escape(task.module_task.storage_identifier)}(?=\/|\z)/, task.id.to_s)
      end
      "#{to_path}#{name}"
    }
  end

  REPLACEMENTS_PERL_COMMAND = [
    ['[\\\\]u0000','[NUL]'],
    ['[\\\\]u0001','[SOH]'],
    ['[\\\\]u0002','[STX]'],
    ['[\\\\]u0003','[ETX]'],
    ['[\\\\]u0004','[EOT]'],
    ['[\\\\]u0005','[ENQ]'],
    ['[\\\\]u0006','[ACK]'],
    ['[\\\\]u0007','[BEL]'],
    ['[\\\\]u0008','[BS]'],
    ['(?<![\\\\])[\\\\]b','[BS]'],
    ['[\\\\]u0009','[HT]'],
    ['[\\\\]u000A','[LF]'],
    ['[\\\\]u000B','[VT]'],
    ['[\\\\]u000C','[FF]'],
    ['(?<![\\\\])[\\\\]f','[FF]'],
    ['[\\\\]u000D','[CR]'],
    ['(?<![\\\\])[\\\\]r','[CR]'],
    ['[\\\\]u000E','[SO]'],
    ['[\\\\]u000F','[SI]'],
    ['[\\\\]u0010','[DLE]'],
    ['[\\\\]u0011','[DC1]'],
    ['[\\\\]u0012','[DC2]'],
    ['[\\\\]u0013','[DC3]'],
    ['[\\\\]u0014','[DC4]'],
    ['[\\\\]u0015','[NAK]'],
    ['[\\\\]u0016','[SYN]'],
    ['[\\\\]u0017','[ETB]'],
    ['[\\\\]u0018','[CSN]'],
    ['[\\\\]u0019','[EM]'],
    ['[\\\\]u001A','[SUB]'],
    ['[\\\\]u001B','[ESC]'],
    ['[\\\\]u001C','[FS]'],
    ['[\\\\]u001D','[GS]'],
    ['[\\\\]u001E','[RS]'],
    ['[\\\\]u001F','[US]']
  ].map { |r| "s/#{r[0]}/#{r[1]}/gi" }.join(';').freeze

  #
  # Ensure that the contents of a file appear to be valid UTF8, on retry convert to ASCII to ensure
  #
  def ensure_utf8_code(output_filename, force_ascii)
    # puts "Converting #{output_filename} to utf8"
    tmp_filename = Dir::Tmpname.create(["new", ".code"]) { |name| raise Errno::EEXIST if File.exist?(name) }
    escaped_filename = output_filename.to_s.shellescape

    # Convert to utf8 from read encoding
    if force_ascii
      `iconv -c -t ascii #{escaped_filename} > "#{tmp_filename}"`
    else
      `iconv -c -t UTF-8 #{escaped_filename} > "#{tmp_filename}"`
    end

    # Remove utf8 control character sequences
    `perl -i -pe '#{FileHelper::REPLACEMENTS_PERL_COMMAND}' "#{tmp_filename}"`

    # Move into place
    FileUtils.mv(tmp_filename, output_filename)
  end

  def process_audio(input_path, output_path)
    logger.info("Trying to process audio in FileHelper")
    path = Doubtfire::Application.config.institution[:ffmpeg]
    out_text, error_text, status = Open3.capture3(
      'timeout', '-k', '2', '20',
      'nice', '-n', '10',
      path,
      '-loglevel', 'quiet',
      '-y',
      '-i', input_path.to_s,
      '-ac', '1',
      '-ar', '16000',
      '-sample_fmt', 's16',
      output_path.to_s
    )

    return true if status.success?

    logger.error(
      "Failed to process audio submission from #{input_path} to #{output_path}. " \
      "Exit status: #{status.exitstatus}. STDERR: #{error_text.presence || '(none)'}. " \
      "STDOUT: #{out_text.presence || '(none)'}"
    )
    false
  rescue => e
    logger.error "Failed to process audio submission from #{input_path} to #{output_path}. Rescued with error:\n\t#{e.message}"
    false
  end

  def sorted_timestamp_entries_in_dir(path)
    Dir.entries(path).grep(/\d+/).sort_by { |x| File.basename(x) }.reverse
  end

  def latest_submission_timestamp_entry_in_dir(path)
    sorted_timestamp_entries_in_dir(path)[0]
  end

  def root_submission_history_dir(archived: false)
    file_server = if archived
                    archive_root
                  else
                    student_work_root
                  end

    "#{file_server}/submission_history/" # trust the server config and passed in type for paths
  end

  def unit_submission_history_dir(unit, archived: true)
    dst = if (unit.archived && archived) || (archived == :force)
            "#{archive_root}/"
          else
            "#{student_work_root}/"
          end

    dst << sanitized_path('submission_history', "#{unit.code}-#{unit.id}")
  end

  def project_submission_history_dir(project, username: nil, archived: true)
    username = project.student.username.to_s if username.nil?
    dst = unit_submission_history_dir(project.unit, archived: archived)

    File.join(dst, sanitized_path(username))
  end

  def task_submission_identifier_path(type, task)
    if task.module_task
      return "#{student_work_root}/module_tasks/#{task.module_task.id}/history/#{sanitized_path(type.to_s)}"
    end

    "#{project_submission_history_dir(task.project)}/#{sanitized_path(type.to_s, task.id.to_s)}"
  end

  def task_submission_identifier_path_with_timestamp(type, task, timestamp)
    "#{task_submission_identifier_path(type, task)}/#{sanitized_path(timestamp.to_s)}"
  end

  # Apply line wrapping to a given file, returns true when line wrapping is necessary.
  # The default 160-character limit is about two lines in the rendered PDF.
  # There is also a hard limit of 1000 characters, anything longer will be truncated to 1000 characters.
  def line_wrap(path, width: 160)
    hard_limit = 1000
    dir = File.dirname(path)
    basename = File.basename(path)
    temp_file = Tempfile.new('truncated_file')
    output = Tempfile.new('wrapped_file')
    begin
      logger.debug "Applying hard column width limit of #{hard_limit} to #{path}"
      system("cut -c-#{hard_limit} #{path.shellescape} > #{temp_file.path}", exception: true)
      logger.debug "Applying line wrapping on #{temp_file.path} to limit line width to #{width}"
      system("fold --width #{width} #{temp_file.path} > #{output.path}", exception: true)
      # compare input and output files, replace the output with a symlink if they are identical
      system "diff #{path.shellescape} #{output.path} > /dev/null"
      case $CHILD_STATUS.exitstatus
      when 0
        logger.debug "File #{path} does not contain lines longer than #{width}"
        false
      when 1
        logger.debug "File #{path} contains lines longer than #{width}, line wrapping has been applied"
        File.copy_stream(output.path, path.shellescape)
        true
      else
        raise "Error comparing original and line-wrapped files!"
      end
    rescue => e
      logger.error "Failed to apply line wrapping on #{path}. Rescued with error:\n\t#{e.message}"
    end
  ensure
    temp_file.close
    temp_file.unlink
    output.close
    output.unlink
  end
  # Export functions as module functions
  module_function :accept_file
  module_function :word_document?
  module_function :word_document_conversion_configured?
  module_function :encrypted_word_document?
  module_function :gotenberg_work_id
  module_function :convert_word_document_to_pdf
  module_function :run_word_document_conversion
  module_function :word_document_conversion_command
  module_function :gotenberg_volume_arguments
  module_function :sanitized_path
  module_function :sanitized_filename
  module_function :task_file_dir_for_unit
  module_function :tmp_file_dir
  module_function :tmp_file
  module_function :student_group_work_dir
  module_function :student_work_dir
  module_function :student_work_root
  module_function :archive_root
  module_function :dir_for_unit_code_and_id
  module_function :unit_dir
  module_function :root_portfolio_dir
  module_function :unit_portfolio_dir
  module_function :unit_analytics_dir
  module_function :unit_task_status_snapshot_path
  module_function :unit_task_status_snapshot_stats_path
  module_function :unit_task_status_snapshot_stats_meta_path
  module_function :snapshot_csv_filename
  module_function :unit_work_root
  module_function :project_work_root
  module_function :student_portfolio_dir
  module_function :student_portfolio_path
  module_function :comment_attachment_path
  module_function :engagement_attachment_path
  module_function :comment_prompt_path
  module_function :comment_reply_prompt_path
  module_function :compress_image_to_dest
  module_function :compress_pdf
  module_function :qpdf
  module_function :move_files
  module_function :validate_pdf
  module_function :zip_path_safe?
  module_function :zip_entry_limit
  module_function :zip_compression_ratio_limit
  module_function :zip_uncompressed_size_multiplier
  module_function :zip_nested_archive?
  module_function :validate_zip_upload_entry!
  module_function :validate_zip_file
  module_function :validate_tar_file
  module_function :validate_zip_upload
  module_function :zip_tree_add_path
  module_function :zip_tree_walk
  module_function :zip_file_tree
  module_function :copy_pdf
  module_function :read_file_to_str
  module_function :path_to_plagarism_html
  module_function :save_plagiarism_html
  module_function :delete_plagarism_html
  module_function :delete_group_submission
  module_function :zip_file_path_for_group_done_task
  module_function :zip_file_path_for_done_task
  module_function :zip_file_path_for_discussion_prompts
  module_function :compress_done_files
  module_function :move_compressed_task_to_new
  module_function :recursively_add_dir_to_zip
  module_function :write_entries_to_zip
  module_function :ensure_utf8_code
  module_function :process_audio
  module_function :sorted_timestamp_entries_in_dir
  module_function :latest_submission_timestamp_entry_in_dir
  module_function :root_submission_history_dir
  module_function :unit_submission_history_dir
  module_function :project_submission_history_dir
  module_function :task_submission_identifier_path
  module_function :task_submission_identifier_path_with_timestamp
  module_function :known_extension?
  module_function :pages_in_pdf
  module_function :line_wrap
  module_function :root_jplag_report_dir
  module_function :unit_jplag_report_dir
  module_function :task_jplag_report_dir
  module_function :task_jplag_report_path
end
