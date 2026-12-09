# frozen_string_literal: true

require 'set'

class StudentWorkUsageScanner
  def self.for_unit(unit)
    root = File.expand_path(Doubtfire::Application.config.student_work_dir)
    archive_root = File.expand_path(Doubtfire::Application.config.archive_dir)
    unit_name = FileHelper.sanitized_path("#{unit.code}-#{unit.id}")
    bases = [root, archive_root].uniq.select { |base| base == root || base.start_with?("#{root}/") }
    paths = bases.flat_map do |base|
      [
        File.join(base, unit_name),
        File.join(base, 'portfolio', unit_name),
        File.join(base, 'submission_history', unit_name),
        File.join(base, 'jplag', 'results', unit_name)
      ]
    end

    new(root: root, paths: paths)
  end

  def initialize(root: Doubtfire::Application.config.student_work_dir, paths: nil)
    @root = File.expand_path(root)
    @paths = paths || [@root]
    archive_root = File.expand_path(Doubtfire::Application.config.archive_dir)
    @archive_parts = archive_root.start_with?("#{@root}/") ? archive_root.delete_prefix("#{@root}/").split('/') : []
  end

  def scan
    raise Errno::ENOENT, @root unless File.directory?(@root)

    @categories = Hash.new(0)
    @file_types = Hash.new(0)
    @seen_hardlinks = Set.new
    @file_count = 0
    @directory_count = 0
    @current_file_count = 0
    @checkpoint_file_count = 0
    @checkpoint_bytes = 0

    @paths.each { |path| scan_path(path) }

    current_bytes = @categories.values.sum
    {
      usedBytes: current_bytes + @checkpoint_bytes,
      currentBytes: current_bytes,
      checkpointBytes: @checkpoint_bytes,
      categories: @categories,
      fileTypes: @file_types,
      fileCount: @file_count,
      directoryCount: @directory_count,
      currentFileCount: @current_file_count,
      checkpointFileCount: @checkpoint_file_count
    }
  end

  private

  def scan_path(path)
    stat = File.lstat(path)
    if stat.nlink > 1 && !stat.directory?
      identity = [stat.dev, stat.ino]
      return if @seen_hardlinks.include?(identity)

      @seen_hardlinks.add(identity)
    end

    bytes = stat.blocks * 512
    parts = path.delete_prefix("#{@root}/").split('/')
    checkpoint = parts.first&.start_with?('.ckpt_')
    if checkpoint
      @checkpoint_bytes += bytes
    else
      parts = parts.drop(@archive_parts.length) if @archive_parts.any? && parts.first(@archive_parts.length) == @archive_parts
      @categories[category_for(parts)] += bytes
    end

    if stat.directory?
      @directory_count += 1
      @file_types['directory'] += bytes unless checkpoint
      if path == @root
        # Attribute hard-linked blocks to current files before checkpoint copies.
        current, checkpoints = Dir.children(path).partition { |name| !name.start_with?('.ckpt_') }
        (current + checkpoints).each { |name| scan_path(File.join(path, name)) }
      else
        Dir.each_child(path) { |name| scan_path(File.join(path, name)) }
      end
    else
      @file_count += 1
      if checkpoint
        @checkpoint_file_count += 1
      else
        @current_file_count += 1
        @file_types[file_type_for(path, stat)] += bytes
      end
    end
  rescue Errno::ENOENT
    # A submission may be moved or deleted while this directory is being scanned.
    nil
  end

  def category_for(parts)
    return 'portfolio_backups' if parts.first == 'portfolio' && backup_pdf?(parts.last)
    return 'portfolio_pdfs' if parts.first == 'portfolio'
    return 'submission_history' if parts.first == 'submission_history'
    return 'jplag_reports' if parts.first == 'jplag'
    return 'temporary_files' if %w[tmp new in_process].include?(parts.first)
    return 'analytics' if parts[1] == 'analytics'
    return 'task_files' if parts[1] == 'TaskFiles'
    return 'unit_content_sites' if %w[content_sites ContentSites].include?(parts[1])

    case parts[2]
    when 'pdf'
      backup_pdf?(parts.last) ? 'task_pdf_backups' : 'task_pdfs'
    when 'done' then 'completed_submissions'
    when 'comment' then 'comment_attachments'
    when 'discussion' then 'discussion_attachments'
    when 'engagement' then 'engagement_attachments'
    when 'plagarism'
      parts.last&.match?(/\A\d+-tii\.pdf\z/i) ? 'tii_pdfs' : 'other'
    else 'other'
    end
  end

  def backup_pdf?(name)
    name&.match?(/\.pdf\.(?:old|bak)\z/i)
  end

  def file_type_for(path, stat)
    return 'symlink' if stat.symlink?
    return 'other' unless stat.file?
    return 'pdf backup' if backup_pdf?(File.basename(path))

    File.extname(path).downcase.delete_prefix('.').presence || 'no extension'
  end
end
