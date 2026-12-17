require 'digest'
require 'zip'

# A file a student (or their group, for group tasks) has uploaded for one of a task's
# upload requirements. Files are saved as soon as they are uploaded and stay between
# submissions, so a resubmission starts from the files already there.
#
# The row records the file's details; the file itself is stored on disk in the
# owner's working folder, named after the upload requirement (e.g. file0.jpg).
# A copy of each file as last submitted is kept in a "previous" subfolder, so a
# student who replaces or removes a file by mistake can put it back.
class SubmissionWorkingFile < ApplicationRecord
  # Raised when an uploaded file can't be accepted, with a message for the student.
  class RejectedFile < StandardError; end

  PREVIOUS_FOLDER = 'previous'.freeze
  UNKNOWN_CONTENT_TYPE = 'application/octet-stream'.freeze

  belongs_to :task_definition, optional: false
  belongs_to :project, optional: true
  belongs_to :group, optional: true
  belongs_to :uploaded_by, class_name: 'User', optional: true

  validates :upload_requirement_key, :original_filename, :byte_size, :sha256, presence: true
  validate :exactly_one_owner

  # Only the current file is removed: the last submitted copy stays so it can be restored.
  after_destroy_commit :delete_stored_file

  # Save (or replace) the file for one upload requirement of a task.
  #
  # @param task [Task] the task the file is for; group tasks store it for the group
  # @param key [String] the upload requirement key, e.g. "file0"
  # @param file [Hash] the uploaded file, with :filename and :tempfile
  # @param user [User] who is uploading
  # @return [SubmissionWorkingFile]
  # @raise [RejectedFile] when the requirement doesn't exist or the file isn't acceptable
  def self.store!(task:, key:, file:, user:)
    requirement = requirement_for!(task, key)
    kind = requirement['type'] == 'archive' ? 'zip' : requirement['type']
    check_file!(file, requirement['name'], kind)

    task.submission_lock_target.with_lock do
      working_file = find_or_build(task, key)
      working_file.save_upload!(file, kind, user)
      working_file
    end
  end

  # Put back the file as it was last submitted, for one upload requirement.
  # @raise [RejectedFile] when there is no last submitted copy to restore
  def self.restore_previous!(task:, key:)
    requirement = requirement_for!(task, key)

    task.submission_lock_target.with_lock do
      working_file = find_or_build(task, key)
      working_file.restore_previous!(requirement)
      working_file
    end
  end

  def self.requirement_for!(task, key)
    requirement = task.upload_requirements.find { |req| req['key'] == key }
    raise RejectedFile, "This task has no upload requirement '#{key}'." if requirement.nil?

    requirement
  end

  def self.find_or_build(task, key)
    working_file = task.working_files.find_or_initialize_by(upload_requirement_key: key)
    working_file.assign_attributes(owner_attributes(task))
    working_file
  end

  def self.check_file!(file, name, kind)
    result = FileHelper.accept_file(file, name, kind)
    raise RejectedFile, "'#{name}' is invalid: #{result[:msg]}" unless result[:accepted]

    max_size = Task.max_submission_file_size
    return if File.size(file['tempfile'].path) <= max_size

    raise RejectedFile, "'#{name}' exceeds the #{max_size / 1_000_000}MB file limit. Try compressing or reformat and upload it again."
  end

  # The file's extension, keeping .tar.gz whole (File.extname would give only .gz).
  def self.extension_for(filename)
    FileHelper.file_extension(filename)
  end

  # Names of the upload requirements that have no saved file yet, in requirement order.
  def self.missing_requirement_names(task)
    saved_keys = task.working_files.pluck(:upload_requirement_key)
    task.upload_requirements.reject { |req| saved_keys.include?(req['key']) }.map { |req| req['name'] }
  end

  # True when at least one saved file differs from the task's last submission.
  def self.changed_since_submission?(task)
    task.working_files.any?(&:changed_since_submission?)
  end

  # Names of the files the tutor asked to be replaced that are still as last submitted.
  def self.unreplaced_files_to_fix(task)
    keys = task.files_to_fix
    return [] if keys.empty?

    changed_keys = task.working_files.select(&:changed_since_submission?).map(&:upload_requirement_key)
    task.upload_requirements.select { |req| keys.include?(req['key']) && changed_keys.exclude?(req['key']) }.map { |req| req['name'] }
  end

  # One marker per upload requirement saying whether a file is saved for it, without the
  # file itself: enough for the upload dialog's rows and for tutors to see what's there.
  def self.required_file_markers(task)
    saved = task.working_files.includes(:uploaded_by).index_by(&:upload_requirement_key)
    restorable = previous_version_keys(task)
    to_fix = task.files_to_fix

    task.upload_requirements.map do |req|
      key = req['key']
      file_marker(saved[key]).merge(
        key: key,
        name: req['name'],
        can_restore: restorable.include?(key),
        fix_requested: to_fix.include?(key)
      )
    end
  end

  def self.file_marker(working_file)
    return { uploaded: false, filename: nil, byte_size: nil, changed_since_submission: false, uploaded_at: nil, uploaded_by: nil } if working_file.nil?

    user = working_file.uploaded_by
    {
      uploaded: true,
      filename: working_file.original_filename,
      byte_size: working_file.byte_size,
      changed_since_submission: working_file.changed_since_submission?,
      uploaded_at: working_file.updated_at,
      uploaded_by: user && { id: user.id, name: user.name }
    }
  end

  # Keys of the upload requirements that have a last submitted copy to restore.
  def self.previous_version_keys(task)
    folder = folder_for(task)
    return [] if folder.nil?

    task.upload_requirements.map { |req| req['key'] }.select do |key|
      Dir.glob(File.join(folder, PREVIOUS_FOLDER, "#{key}.*")).any?
    end
  end

  # The saved files in the shape Task#accept_submission expects, in upload requirement
  # order. Each file is opened for reading: the caller must close them with close_files.
  def self.submission_files(task)
    saved = task.working_files.index_by(&:upload_requirement_key)

    task.upload_requirements.map do |req|
      working_file = saved.fetch(req['key'])
      path = working_file.stored_path
      {
        id: req['key'],
        name: req['name'],
        type: req['type'] == 'archive' ? 'zip' : req['type'],
        filename: "#{File.basename(working_file.original_filename, extension_for(working_file.original_filename))}#{extension_for(path)}",
        'tempfile' => File.open(path, 'rb')
      }
    end
  end

  def self.close_files(files)
    files&.each { |file| file['tempfile']&.close }
  end

  # Record the saved files as the ones just submitted, so the next resubmission can tell
  # whether anything changed, and keep a copy of each so it can be restored.
  def self.mark_submitted!(task)
    task.working_files.find_each do |working_file|
      working_file.keep_as_previous!
      working_file.update!(previous_sha256: working_file.sha256)
    end
    task.clear_files_to_fix!
  end

  # Fill an empty set of saved files from the task's last submission. Used for tasks
  # submitted before files were saved on upload, so a resubmission still starts from
  # them. Files are matched to requirements by their numbered name (e.g. 001-code.cpp),
  # so nothing is filled if the number of upload requirements has changed since.
  def self.seed_from_last_submission!(task)
    return if task.working_files.exists?

    zip_path = task.zip_file_path_for_done_task
    return unless zip_path && File.exist?(zip_path)

    task.submission_lock_target.with_lock do
      Zip::File.open(zip_path) do |zip|
        entries = zip.entries.reject(&:name_is_directory?).select { |entry| upload_index(entry.name) }
        next if entries.length != task.upload_requirements.length

        entries.each { |entry| seed_entry!(task, entry) }
      end
    end
  end

  def self.upload_index(name)
    File.basename(name)[/\A(\d+)-/, 1]&.to_i
  end

  def self.seed_entry!(task, entry)
    requirement = task.upload_requirements[upload_index(entry.name)]
    return if requirement.nil?

    find_or_build(task, requirement['key']).save_seeded!(entry, requirement)
  end

  def self.owner_attributes(task)
    if task.group_task?
      { group: task.group, project: nil }
    else
      { project: task.project, group: nil }
    end
  end

  # The working folder for a task's owner, or nil for a group task with no group.
  def self.folder_for(task)
    owner = owner_attributes(task)
    return nil if owner[:group].nil? && owner[:project].nil?

    new(owner.merge(task_definition_id: task.task_definition_id)).folder
  end

  # The folder holding this owner's working files for the task definition. It is built from
  # ids only, so the file can still be found while its project or task definition is deleted.
  def folder
    owner = group_id ? "group-#{group_id}" : "project-#{project_id}"
    File.join(
      Doubtfire::Application.config.student_work_dir,
      'working',
      FileHelper.sanitized_path(owner, task_definition_id.to_s)
    )
  end

  # The stored file on disk, or nil if it is missing.
  def stored_path
    stored_files.first
  end

  # The last submitted copy of this requirement's file, or nil if there is none.
  def previous_path
    Dir.glob(File.join(folder, PREVIOUS_FOLDER, "#{upload_requirement_key}.*")).first
  end

  # True when the file differs from the one in the last submission (or there was none).
  def changed_since_submission?
    previous_sha256.nil? || sha256 != previous_sha256
  end

  # Copy the upload into place, converting images to JPG, then record its details.
  # The new file is prepared first, so a failed upload leaves the previous file in place.
  def save_upload!(file, kind, user)
    FileUtils.mkdir_p(folder)
    extension = kind == 'image' ? '.jpg' : self.class.extension_for(file[:filename])
    prepared = File.join(folder, ".uploading-#{upload_requirement_key}#{extension}")

    begin
      prepare_file(file['tempfile'].path, prepared, kind)

      delete_stored_file
      destination = File.join(folder, "#{upload_requirement_key}#{extension}")
      FileUtils.mv(prepared, destination)
    ensure
      FileUtils.rm_f(prepared)
    end

    self.original_filename = file[:filename].to_s
    self.content_type = kind == 'image' ? 'image/jpeg' : (file[:type].presence || UNKNOWN_CONTENT_TYPE)
    record_file_details(destination)
    self.previous_sha256 ||= previous_file_sha256
    self.uploaded_by = user
    save!
  end

  # Save a file taken from the last submission's zip. It counts as unchanged.
  def save_seeded!(entry, requirement)
    FileUtils.mkdir_p(folder)
    extension = self.class.extension_for(entry.name)
    destination = File.join(folder, "#{upload_requirement_key}#{extension}")
    delete_stored_file
    entry.extract(File.basename(destination), destination_directory: folder) { true }

    self.original_filename = requirement_filename(requirement, extension)
    self.content_type = Rack::Mime.mime_type(extension, UNKNOWN_CONTENT_TYPE)
    record_file_details(destination)
    self.previous_sha256 = sha256
    self.uploaded_by = nil
    keep_as_previous!
    save!
  end

  # Put the last submitted copy back as the current file.
  def restore_previous!(requirement)
    source = previous_path
    raise RejectedFile, "There is no submitted file to restore for '#{requirement['name']}'." if source.nil?

    FileUtils.mkdir_p(folder)
    extension = self.class.extension_for(source)
    destination = File.join(folder, "#{upload_requirement_key}#{extension}")
    delete_stored_file
    FileUtils.cp(source, destination)

    self.original_filename = requirement_filename(requirement, extension)
    self.content_type = Rack::Mime.mime_type(File.extname(destination), UNKNOWN_CONTENT_TYPE)
    record_file_details(destination)
    self.previous_sha256 = sha256
    self.uploaded_by = nil
    save!
  end

  # Copy the current file into the "previous" folder, replacing any older copy.
  def keep_as_previous!
    source = stored_path
    return if source.nil?

    previous_folder = File.join(folder, PREVIOUS_FOLDER)
    FileUtils.mkdir_p(previous_folder)
    FileUtils.rm_f(Dir.glob(File.join(previous_folder, "#{upload_requirement_key}.*")))
    FileUtils.cp(source, File.join(previous_folder, File.basename(source)))
  end

  private

  def prepare_file(source, prepared, kind)
    if kind == 'image'
      return if FileHelper.compress_image_to_dest(source, prepared, true)

      raise RejectedFile, 'The image could not be processed. Export it as a smaller JPEG or PNG and upload it again.'
    end

    FileUtils.cp(source, prepared)
  end

  def record_file_details(path)
    self.byte_size = File.size(path)
    self.sha256 = Digest::SHA256.file(path).hexdigest
  end

  # A new row for a requirement that was submitted before still knows what was submitted.
  def previous_file_sha256
    path = previous_path
    path && Digest::SHA256.file(path).hexdigest
  end

  def requirement_filename(requirement, extension)
    name = requirement['name'].to_s
    name.downcase.end_with?(extension) ? name : "#{name}#{extension}"
  end

  def stored_files
    Dir.glob(File.join(folder, "#{upload_requirement_key}.*"))
  end

  def delete_stored_file
    FileUtils.rm_f(stored_files)
  end

  def exactly_one_owner
    return if project_id.present? ^ group_id.present?

    errors.add(:base, 'A working file must belong to either a project or a group')
  end
end
