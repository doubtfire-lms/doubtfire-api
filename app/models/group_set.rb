class GroupSet < ApplicationRecord
  belongs_to :unit, optional: false
  has_many :task_definitions, dependent: :nullify
  has_many :preference_task_definitions, class_name: 'TaskDefinition', foreign_key: :preference_group_set_id, inverse_of: :preference_group_set, dependent: :nullify
  has_many :groups, dependent: :destroy
  has_many :group_preferences, dependent: :delete_all

  # Meeting places and times: the tutorials in this stream are the slots groups meet in
  belongs_to :meeting_tutorial_stream, class_name: 'TutorialStream', optional: true, inverse_of: :meeting_group_sets
  has_many :group_meeting_slots, dependent: :delete_all
  has_many :meeting_time_preferences, dependent: :delete_all

  # direct: students join groups themselves, or staff add them
  # preferential: students list preferences and the system allocates them
  enum :allocation_type, { direct: 0, preferential: 1 }

  # Meeting times are listed in week order
  DAY_ORDER = %w[monday tuesday wednesday thursday friday saturday sunday].freeze

  validates :name, uniqueness: {
    scope: :unit,
    message: "should be unique within a unit"
  }
  validates :capacity, numericality: { greater_than_or_equal_to: 2 }, unless: -> { capacity.nil? }
  validates :max_preferences, numericality: { only_integer: true, greater_than_or_equal_to: 1 }, allow_nil: true
  validates :max_avoids, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :late_preference_days, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  validates_associated :groups
  validate :must_be_in_same_tutorial, if: :keep_groups_in_same_class
  validate :allocation_type_fixed_once_allocated
  validate :preferences_open_before_they_close
  validate :meeting_stream_must_be_in_unit
  validate :meeting_stream_fixed_while_groups_have_slots

  before_create :assign_allocation_seed

  #
  # Permissions around group set data
  #
  def self.permissions
    # What can students do with group sets?
    student_role_permissions = [
      :get_groups
    ]
    # What can tutors do with group sets?
    tutor_role_permissions = [
      :get_groups,
      :join_group,
      :create_group
    ]
    # What can convenors do with group sets?
    convenor_role_permissions = [
      :get_groups,
      :join_group,
      :create_group
    ]
    # What can nil users do with group sets?
    nil_role_permissions = []

    # Return permissions hash
    {
      admin: convenor_role_permissions,
      convenor: convenor_role_permissions,
      tutor: tutor_role_permissions,
      student: student_role_permissions,
      nil: nil_role_permissions
    }
  end

  def specific_permission_hash(role, perm_hash, _other)
    result = perm_hash[role] unless perm_hash.nil?
    # Students only create and join groups themselves in direct group sets
    if result && role == :student && !locked && direct?
      result << :create_group if allow_students_to_create_groups
      result << :join_group if allow_students_to_manage_groups
    end
    result
  end

  delegate :role_for, to: :unit

  def allocated?
    allocated_at.present?
  end

  # nil for direct group sets, otherwise :not_open, :open, :closed or :allocated
  def preference_status(now = Time.zone.now)
    return nil unless preferential?
    return :allocated if allocated?
    return :not_open if preferences_open_at.present? && now < preferences_open_at
    return :closed if locked || (preferences_due_at.present? && now >= preferences_due_at)

    :open
  end

  def preferences_open?(now = Time.zone.now)
    preference_status(now) == :open
  end

  # Can this student change their preferences right now? After allocation,
  # students who enrolled late and are not in a group get their own window.
  def preferences_open_for?(project, now = Time.zone.now)
    return preferences_open?(now) unless allocated?
    return false if locked || late_placement_done?(project)

    now < late_preferences_due_at(project)
  end

  # When a late enrolment's own preference window closes
  def late_preferences_due_at(project)
    [project.created_at, allocated_at].compact.max + late_preference_days.days
  end

  # Late placement only applies to students who have never been in a group in
  # this set, so staff can take a student out without the system putting them back.
  def late_placement_done?(project)
    GroupMembership.joins(:group).where(project_id: project.id, groups: { group_set_id: id }).exists?
  end

  # The tutorials whose groups this student can list and be placed in.
  # nil means any group.
  def allowed_tutorial_ids_for(project, tutorials = unit.tutorials.to_a)
    return nil unless keep_groups_in_same_class

    if allow_preferences_outside_tutorial
      tutorials.select { |t| t.campus_id.nil? || project.campus_id.nil? || t.campus_id == project.campus_id }.map(&:id)
    else
      project.tutorial_enrolments.map(&:tutorial_id)
    end
  end

  def eligible_group_ids_for(project)
    allowed = allowed_tutorial_ids_for(project)
    scope = Group.where(group_set_id: id)
    scope = scope.where(tutorial_id: allowed) unless allowed.nil?
    scope.pluck(:id)
  end

  def meeting_slots?
    meeting_tutorial_stream_id.present?
  end

  # Every meeting slot: the tutorials in the meeting stream
  def meeting_slots
    return Tutorial.none unless meeting_slots?

    Tutorial.where(tutorial_stream_id: meeting_tutorial_stream_id)
  end

  # The slots a student can attend: those at their campus, or with no campus
  def meeting_slots_for(project, slots = meeting_slots.to_a)
    slots.select { |slot| slot.campus_id.nil? || project.campus_id.nil? || slot.campus_id == project.campus_id }
  end

  # The [day, time] pairs a student can rank. Slots at the same time share one entry.
  def meeting_times_for(project)
    meeting_slots_for(project).map { |slot| [slot.meeting_day, slot.meeting_time] }.uniq.sort_by do |day, time|
      [DAY_ORDER.index(day.to_s.downcase) || DAY_ORDER.size, time.to_s]
    end
  end

  def must_be_in_same_tutorial
    if keep_groups_in_same_class
      groups.each do |grp|
        unless grp.all_members_in_tutorial?
          errors.add(:groups, "exist where some members are not in the group's tutorial")
        end
      end
    end
  end

  private

  def meeting_stream_must_be_in_unit
    return if meeting_tutorial_stream.nil? || meeting_tutorial_stream.unit_id == unit_id

    errors.add(:meeting_tutorial_stream, 'must be in the same unit')
  end

  def meeting_stream_fixed_while_groups_have_slots
    return unless meeting_tutorial_stream_id_changed? && persisted? && group_meeting_slots.exists?

    errors.add(:meeting_tutorial_stream, 'cannot change while groups have meeting slots')
  end

  def allocation_type_fixed_once_allocated
    return unless allocation_type_changed? && allocated_at_in_database.present?

    errors.add(:allocation_type, 'cannot change once groups have been allocated')
  end

  def preferences_open_before_they_close
    return if preferences_open_at.nil? || preferences_due_at.nil? || preferences_open_at < preferences_due_at

    errors.add(:preferences_open_at, 'must be before preferences close')
  end

  def assign_allocation_seed
    self.allocation_seed ||= SecureRandom.random_number(2**31)
  end
end
