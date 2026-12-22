class ProgramSync
  TASK_COMPONENTS = [TaskDefinitionGradeDueDate, DiscussionPrompt, OverseerStep, TaskDefinitionSkillMapping].freeze
  TASK_ASSOCIATIONS = %i[grade_due_dates discussion_prompts overseer_steps task_definition_skill_mappings].freeze
  LOCAL_FIELDS = %w[id created_at updated_at unit_id tutorial_stream_id group_set_id tutorial_id unit_role_id
                    mentor_id task_definition_id unit_content_site_id tii_group_id plagiarism_report_url plagiarism_updated].freeze

  def self.component?(record)
    TASK_COMPONENTS.include?(record.class)
  end

  def self.publish!(record)
    program = record.program_owner
    if record.is_a?(Group)
      rule = ProgramGroupRule.find_by(group_set_id: record.group_set_id)
      rule.with_lock { rule.save! } if rule && record.previously_new_record?
    elsif record.is_a?(TaskDefinition) && record.module_task_definition_id?
      record.reject_program_change!('Learning module placements cannot be Program tasks.')
    end
    program.child_units.find_each do |child|
      new(program, child).publish!(record)
    end
  end

  def self.remove!(record)
    links = ProgramSyncLink.for_source(record).lock.to_a
    if record.is_a?(TaskDefinition)
      definitions = [record.id] + links.map(&:copy_id)
      tasks = Task.where(task_definition_id: definitions)
      if tasks.where.not(submission_date: nil).exists? || TaskSubmission.where(task_id: tasks.select(:id)).exists? ||
         GroupSubmission.exists?(task_definition_id: definitions) || SubmissionHistory.where(task_id: tasks.select(:id)).exists?
        record.reject_program_change!('A submission exists for this Program task. It cannot be deleted.')
      end
      record.unit.unit_content_links.where(context_type: %w[task_definition task_definition_resource],
                                           context_key: record.abbreviation).destroy_all
    end

    if record.is_a?(Group) && !record.destroyed_by_association
      rule = record.group_set.program_group_rule
      if rule && [rule.initial_group_id, rule.advance_from_id, rule.advance_to_id].include?(record.id)
        record.reject_program_change!('Update the Program enrolment rule before deleting this group.')
      end
    end

    links.each do |link|
      copy = record.class.find(link.copy_id)
      ProgramSyncContext.set(copying: true) do
        if copy.is_a?(UnitRole) && copy.is_main_convenor?
          link.destroy!
        elsif copy.is_a?(UnitRole) && link.local_role_id
          copy.update!(role_id: link.local_role_id, observer_only: link.local_observer)
          link.destroy!
        elsif copy.is_a?(UnitRole) && copy.tutorials.exists?
          record.reject_program_change!('Reassign linked tutorials before removing this staff member.')
        elsif copy.is_a?(GroupSet) && (copy.groups.exists? || copy.task_definitions.exists?)
          record.reject_program_change!('Remove groups and task associations before deleting this Program group set.')
        elsif copy.is_a?(Group) && (copy.has_active_group_members? || copy.group_submissions.exists?)
          record.reject_program_change!('Cannot delete a Program group with active members or submissions.')
        else
          copy.destroy!
        end
      end
      refresh_stats(link.unit_id) if record.is_a?(TaskDefinition)
    end
  end

  def self.refresh_stats(unit_id)
    ActiveRecord.after_all_transactions_commit { RefreshUnitProjectTaskStatsJob.perform_async(unit_id) }
  end

  def self.check_staff_change!(role, link)
    source = UnitRole.find(link.source_id)
    role.reject_program_change! if role.will_save_change_to_user_id? || role.will_save_change_to_unit_id?
    return unless role.will_save_change_to_role_id? || role.will_save_change_to_observer_only?

    role.reject_program_change! if !source.observer_only? && (role.observer_only? || (source.is_convenor? && !role.is_convenor?))
    link.update!(local_role_id: role.role_id, local_observer: role.observer_only)
  end

  def initialize(program, child)
    @program = program
    @child = child
    @links = ProgramSyncLink.where(program: program, unit: child)
  end

  def populate!
    @populating = true
    %i[unit_roles tutorial_streams tutorials group_sets groups task_definitions].each do |name|
      @program.public_send(name).find_each do |record|
        publish!(record)
        next unless record.is_a?(TaskDefinition)

        TASK_ASSOCIATIONS.each do |association|
          record.public_send(association).find_each { |item| publish!(item) if item.program_owner }
        end
      end
    end
    @program.unit_content_links.find_each { |link| publish!(link) }
    self.class.refresh_stats(@child.id)
  ensure
    @populating = false
  end

  def publish!(source)
    # Serialize with unlink and do not recreate links after detachment.
    @child.lock! unless @populating
    return unless @child.program_id == @program.id

    ProgramSyncContext.set(copying: true) do
      case source
      when UnitContentSite
        sync_site(source) if link_for(source)
      when UnitContentLink
        sync_content(source) if source.context_type.start_with?('task_definition')
      when UnitRole
        sync_role(source)
      else
        sync_record(source)
      end
    end
  end

  private

  def link_for(source)
    @links.find_by(record_type: source.class.name, source_id: source.id)
  end

  def copy_id(source)
    return if source.nil?

    link_for(source)&.copy_id || source.reject_program_change!('A related Program record has not been synced.')
  end

  def link!(source, copy, **attributes)
    @links.create!(record_type: source.class.name, source_id: source.id, copy_id: copy.id, **attributes)
  end

  def sync_role(source)
    link = link_for(source)
    role = link ? UnitRole.find(link.copy_id) : @child.unit_roles.find_or_initialize_by(user_id: source.user_id)
    local_role = link ? link.local_role_id : role.role_id
    local_role = Role.convenor_id if role.persisted? && role.is_main_convenor?
    observer = link ? link.local_observer : role.observer_only
    # An observer convenor must not elevate an active tutor to active convenor.
    if local_role && observer != source.observer_only?
      role.role_id = observer ? source.role_id : local_role
      role.observer_only = false
    else
      convenor = local_role == Role.convenor_id || source.is_convenor?
      role.role_id = convenor ? Role.convenor_id : Role.tutor_id
      role.observer_only = source.observer_only?
    end
    role.save! if role.changed?
    link!(source, role, local_role_id: local_role, local_observer: observer) unless link
  end

  def sync_record(source)
    link = link_for(source)
    copy = link ? source.class.find(link.copy_id) : source.class.new
    copy.assign_attributes(source.attributes.except(*LOCAL_FIELDS))
    assign_associations(source, copy)
    refresh = copy.is_a?(TaskDefinition) && (copy.new_record? || copy.will_save_change_to_target_grade?)
    copy.save! if copy.changed? || copy.new_record?
    link!(source, copy) unless link
    return unless copy.is_a?(TaskDefinition)

    ProgramTaskFiles.copy!(source, copy) unless link
    self.class.refresh_stats(@child.id) if refresh && !@populating
  end

  def assign_associations(source, copy)
    if self.class.component?(source)
      copy.task_definition_id = copy_id(source.task_definition)
      return
    end
    copy.unit = @child unless source.is_a?(Group)
    case source
    when Tutorial
      copy.unit_role_id = copy_id(source.unit_role)
      copy.tutorial_stream_id = copy_id(source.tutorial_stream)
    when Group
      copy.group_set_id = copy_id(source.group_set)
      copy.tutorial_id = copy_id(source.tutorial)
    when TaskDefinition
      source.reject_program_change!('Learning module placements cannot be Program tasks.') if source.module_task_definition_id?
      copy.group_set_id = copy_id(source.group_set)
      copy.tutorial_stream_id = copy_id(source.tutorial_stream) || @child.tutorial_streams.first&.id if copy.new_record?
    end
  end

  def sync_content(source)
    return unless @program.task_definitions.exists?(abbreviation: source.context_key)

    site = sync_site(source.unit_content_site)
    link = link_for(source)
    copy = link ? @child.unit_content_links.find(link.copy_id) : @child.unit_content_links.build
    copy.update!(context_key: source.context_key, context_type: source.context_type, route: source.route, unit_content_site: site)
    link!(source, copy) unless link
  end

  def sync_site(source)
    link = link_for(source)
    unless link
      site = source.copy_to(@child, program_copy: true)
      link!(source, site)
      return site
    end

    site = @child.unit_content_sites.find(link.copy_id)
    if site.content_version != source.content_version
      File.open(source.archive_path, 'rb') do |archive|
        site.replace_upload!({ tempfile: archive, filename: source.original_filename }, root_dir: source.root_dir)
      end
    end
    site.update!(name: source.name) if site.name != source.name
    site
  end
end
