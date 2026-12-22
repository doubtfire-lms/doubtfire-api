# Keep independent local files so an unlinked Unit can still serve its tasks.
class ProgramTaskFiles
  FILES = %i[task_sheet task_resources task_assessment_resources task_assessment_script task_scorm_data].freeze

  def self.copy!(source, copy)
    ActiveRecord.after_all_transactions_commit do
      next unless ProgramSyncLink.for_source(source).exists?(copy_id: copy.id)

      FILES.each do |file|
        path = source.public_send(file, false)
        destination = copy.public_send(file)
        if File.file?(path)
          FileUtils.cp(path, destination)
          FileUtils.chmod(0o644, destination)
        elsif File.file?(destination)
          FileUtils.rm_f(destination)
        end
      end
    end
  end

  def self.publish!(source)
    return unless source.unit.program_definition_id?

    ProgramSyncLink.for_source(source).find_each { |link| copy!(source, TaskDefinition.find(link.copy_id)) }
  end
end
