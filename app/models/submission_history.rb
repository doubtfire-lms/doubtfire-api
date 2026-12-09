require 'zip'
require 'stringio'

class SubmissionHistory < ApplicationRecord
  belongs_to :task, optional: true
  belongs_to :module_task, optional: true
  has_one :overseer_assessment, dependent: :destroy

  validates :submission_timestamp, presence: true
  validates :submission_timestamp, uniqueness: { scope: :task_id }, unless: :module_task
  validates :submission_timestamp, uniqueness: { scope: :module_task_id }, if: :module_task

  after_destroy :delete_associated_files

  def self.enabled_requirements(task)
    task.upload_requirements.each_index.select do |index|
      task.upload_requirements[index]['submission_history'] == true
    end
  end

  def self.create_archive!(task, submission_timestamp)
    owner = task.module_task ? { module_task: task.module_task } : { task: task }
    if exists?(owner.merge(submission_timestamp: submission_timestamp.to_s))
      raise ActiveRecord::RecordNotUnique, 'Submission history already exists for this task and timestamp'
    end

    enabled_indexes = enabled_requirements(task)
    raise 'No upload requirements are enabled for submission history' if enabled_indexes.empty?

    source_path = FileHelper.zip_file_path_for_done_task(task)
    raise "Submission file not found: #{source_path}" unless File.exist?(source_path)

    history = new(submission_timestamp: submission_timestamp.to_s)
    history.module_task = task.module_task if task.module_task
    history.task = task unless task.module_task
    FileUtils.mkdir_p(history.output_path)

    temporary_history = "#{history.archive_file_name}.tmp-#{SecureRandom.hex(8)}"
    copied_files = 0
    archive_updated = false
    begin
      Zip::File.open(temporary_history, create: true) do |destination|
        copy_archive_entries(history.archive_file_name, destination) if File.exist?(history.archive_file_name)

        Zip::File.open(source_path) do |source|
          source.each do |entry|
            next if entry.name_is_directory?

            file_name = entry.name.split('/').last
            next unless file_name&.match?(/^\d{3}-(?:document|code|image|zip|archive)/)
            upload_index = file_name.to_i
            next unless enabled_indexes.include?(upload_index)

            preview_path = document_preview_path(task, upload_index)
            if file_name.match?(/^\d{3}-document.*\.docx\z/i) && File.exist?(preview_path)
              preview_entry_name = File.join(history.entry_prefix, entry.name.sub(/\.docx\z/i, '.pdf'))
              destination.get_output_stream(preview_entry_name) do |output|
                File.open(preview_path, 'rb') { |input| IO.copy_stream(input, output) }
              end
            else
              destination.get_output_stream(File.join(history.entry_prefix, entry.name)) do |output|
                entry.get_input_stream { |input| IO.copy_stream(input, output) }
              end
            end
            copied_files += 1
          end
        end
      end

      raise 'No selected submission files were found in the completed submission' if copied_files.zero?

      FileUtils.mv(temporary_history, history.archive_file_name)
      archive_updated = true
      system('chmod', 'o+w', history.output_path)
      history.save!
      history
    ensure
      FileUtils.rm_f(temporary_history)
      history.delete_associated_files if archive_updated && !history.persisted?
      if !history.persisted? && Dir.exist?(history.output_path) && Dir.empty?(history.output_path)
        FileUtils.rm_rf(history.output_path)
      end
    end
  end

  def output_path
    if module_task
      return "#{FileHelper.student_work_root}/module_tasks/#{module_task.id}/history/done"
    end

    FileHelper.task_submission_identifier_path(:done, task)
  end

  def task
    association(:task).reader || module_task&.tasks&.first
  end

  def archive_file_name
    File.join(output_path, 'history.zip')
  end

  def entry_prefix
    "#{FileHelper.sanitized_path(submission_timestamp.to_s)}/"
  end

  def submission_entry_prefix
    identifier = module_task ? module_task.storage_identifier : task.id.to_s
    File.join(entry_prefix, identifier, '/')
  end

  # Kept for Overseer compatibility; submissions are entries within this archive.
  def submission_zip_file_name
    archive_file_name
  end

  def submission_zip_data
    buffer = Zip::OutputStream.write_buffer do |output|
      Zip::File.open(archive_file_name) do |archive|
        submission_entries(archive).each do |entry|
          output.put_next_entry(entry.name.delete_prefix(entry_prefix))
          entry.get_input_stream { |input| IO.copy_stream(input, output) }
        end
      end
    end

    buffer.string
  end

  def submission_files?
    return false unless File.exist?(archive_file_name)

    Zip::File.open(archive_file_name) { |archive| submission_entries(archive).any? }
  rescue Zip::Error
    false
  end

  def delete_associated_files
    return unless File.exist?(archive_file_name)

    temporary_history = "#{archive_file_name}.tmp-#{SecureRandom.hex(8)}"

    Zip::File.open(temporary_history, create: true) do |destination|
      self.class.copy_archive_entries(archive_file_name, destination, excluding_prefix: entry_prefix)
    end

    if Zip::File.open(temporary_history) { |archive| archive.entries.empty? }
      FileUtils.rm_f(archive_file_name)
      FileUtils.rm_f(temporary_history)
      FileUtils.rm_rf(output_path) if Dir.empty?(output_path)
    else
      FileUtils.mv(temporary_history, archive_file_name)
    end
  ensure
    FileUtils.rm_f(temporary_history) if temporary_history
  end

  def submission_entries(archive)
    archive.entries.reject(&:name_is_directory?).select do |entry|
      entry.name.start_with?(submission_entry_prefix)
    end
  end

  def self.copy_archive_entries(source_path, destination, excluding_prefix: nil)
    Zip::File.open(source_path) do |source|
      source.each do |entry|
        next if excluding_prefix && entry.name.start_with?(excluding_prefix)

        if entry.name_is_directory?
          destination.mkdir(entry.name) unless destination.find_entry(entry.name)
        else
          destination.get_output_stream(entry.name) do |output|
            entry.get_input_stream { |input| IO.copy_stream(input, output) }
          end
        end
      end
    end
  end

  def self.pending_marker_path(task)
    File.join(FileHelper.task_submission_identifier_path(:pending, task), 'submission-history')
  end

  def self.document_preview_dir(task)
    File.join(FileHelper.task_submission_identifier_path(:pending, task), 'document-previews')
  end

  def self.document_preview_path(task, upload_index)
    File.join(document_preview_dir(task), "#{upload_index.to_s.rjust(3, '0')}-document.pdf")
  end

  def self.stage_document_preview!(task, upload_index, source_path)
    raise "Converted document preview was not found: #{source_path}" unless File.exist?(source_path)

    FileUtils.mkdir_p(document_preview_dir(task))
    FileUtils.cp(source_path, document_preview_path(task, upload_index))
  end

  def self.clear_document_previews(task)
    FileUtils.rm_rf(document_preview_dir(task))
  end

  def self.mark_pending(task)
    marker_path = pending_marker_path(task)
    FileUtils.mkdir_p(File.dirname(marker_path))
    FileUtils.touch(marker_path)
  end

  def self.clear_pending(task)
    FileUtils.rm_f(pending_marker_path(task))
    clear_document_previews(task)

    pending_dir = FileHelper.task_submission_identifier_path(:pending, task)
    FileUtils.rm_rf(pending_dir) if Dir.exist?(pending_dir) && Dir.empty?(pending_dir)
  end

  def self.pending?(task)
    File.exist?(pending_marker_path(task))
  end
end
