class UnitRole < ApplicationRecord
  include ProgramRecord

  # Model associations
  belongs_to :unit, optional: false    # Foreign key
  belongs_to :user, optional: false    # Foreign key

  belongs_to :role, optional: false    # Foreign key

  belongs_to :mentor, class_name: 'UnitRole', optional: true

  has_many :tutorials, class_name: 'Tutorial', dependent: :nullify
  has_many :projects, through: :tutorials
  has_many :tasks, through: :projects
  has_many :task_engagements, through: :tasks
  has_many :comments, through: :tasks

  has_many :tutor_notes, dependent: :destroy

  validates :unit_id, presence: true
  validates :user_id, presence: true
  validates :role_id, presence: true

  validate :ensure_valid_user_for_role
  validate :ensure_convenor, if: :is_main_convenor?
  validate :main_convenor_cant_be_observer

  before_destroy do
    if is_main_convenor?
      errors.add :base, 'Cannot delete this role as the user is the main contact for the unit'
      throw :abort
    end
  end

  scope :tutors,    -> { joins(:role).where('roles.name = :role', role: 'Tutor') }
  scope :convenors, -> { joins(:role).where('roles.name = :role', role: 'Convenor') }

  def tasks_awaiting_feedback
    tasks.joins(:task_definition).where('projects.enrolled = TRUE AND projects.target_grade >= task_definitions.target_grade AND tasks.task_status_id = :status', status: TaskStatus.ready_for_feedback)
  end

  def oldest_task_awaiting_feedback
    tasks_awaiting_feedback
      .includes(project: { unit: { teaching_period: :breaks } })
      .max_by(&:days_awaiting_feedback)
  end

  #
  # Permissions around unit role data
  #
  def self.permissions
    # What can students do with unit roles?
    student_role_permissions = [
      :get
    ]
    # What can tutors do with unit roles?
    tutor_role_permissions = [
      :get,
      :create_tutor_note
    ]
    # What can convenors do with unit roles?
    convenor_role_permissions = [
      :get,
      :delete,
      :delete_tutor_note,
      :create_tutor_note
    ]
    admin_role_permissions = [
      :get,
      :delete_tutor_note,
      :create_tutor_note
    ]
    # What can nil users do with unit roles?
    nil_role_permissions = []

    # Return permissions hash
    {
      student: student_role_permissions,
      tutor: tutor_role_permissions,
      convenor: convenor_role_permissions,
      admin: admin_role_permissions,
      nil: nil_role_permissions
    }
  end

  def self.tasks_to_review(user)
    Tutorial.find_by(user: user)
            .map(&:projects)
            .flatten
            .map(&:tasks)
            .flatten
            .select(&:reviewable?)
  end

  def role_for(user)
    unit_role = unit.role_for(user)
    unit_role = nil if unit_role == Role.student && self.user != user
    unit_role
  end

  def is_tutor?
    role == Role.tutor
  end

  def is_student?
    role == Role.student
  end

  def is_convenor?
    role == Role.convenor
  end

  def is_teacher?
    is_tutor? || is_convenor?
  end

  def has_students?
    number_of_students > 0
  end

  def number_of_students
    projects.where(enrolled: true).count
  end

  #
  # Add data to the summary stats about this staff member
  #
  def populate_summary_stats(summary_stats, tutorial_stream, tutorial, row)
    data = {}

    data[:staff] = user
    data[:unit_role] = self

    stream_tasks = Task.joins(:task_definition)
                       .where(project_id: tutorial.projects.select(:id), task_definitions: { tutorial_stream_id: tutorial_stream.id })
    week = summary_stats[:week_start]...summary_stats[:week_end]
    data[:weekly_engagements_count] = TaskEngagement.where(task_id: stream_tasks.select(:id), engagement_time: week).count

    # Module submissions live on the module task. Only the teaching task that was marked
    # records the engagement, even when another unit received the submission.
    if summary_stats[:module_stream_ids].include?(tutorial_stream.id)
      module_tasks = stream_tasks.where.not(module_task_id: nil)
      module_assessments = TaskEngagement.staff_assessments.where(task_id: module_tasks.select(:id))
      data[:weekly_module_assessments] = module_assessments.where(engagement_time: week).count
      data[:total_module_assessments] = module_assessments.where(engagement_time: ...week.end).count
    else
      data[:weekly_module_assessments] = 0
      data[:total_module_assessments] = 0
    end

    tutorial_tasks = tasks_awaiting_feedback
      .joins(task_definition: :tutorial_stream)
      .joins(project: { tutorial_enrolments: :tutorial })
      .where(tutorials: { id: tutorial.id })
      .where(task_definitions: { tutorial_stream_id: tutorial_stream.id })
      .distinct

    if tutorial_tasks.count > 0
      oldest_task = tutorial_tasks
        .includes(project: { unit: { teaching_period: :breaks } })
        .max_by(&:days_awaiting_feedback)

      data[:oldest_task_days] = oldest_task&.days_awaiting_feedback || 0
      data[:tasks_awaiting_feedback_count] = tutorial_tasks.count
    else
      data[:oldest_task_days] = 0
      data[:tasks_awaiting_feedback_count] = 0
    end

    data[:number_of_students] = tutorial.projects.count
    tutorial_comments = TaskComment.for_teaching_tasks(stream_tasks)
                                   .where(content_type: %i[text assessment audio image pdf discussion extension discussed_in_class])
    weekly_comments = tutorial_comments.where(created_at: week)
    data[:total_comments] = tutorial_comments.where(user_id: user_id)
    data[:sent_comments] = weekly_comments.where(user_id: user_id)
    data[:received_comments] = weekly_comments.where(recipient_id: user_id)
    data[:total_tasks_discussed] = data[:total_comments].where(content_type: :discussed_in_class)
    data[:weekly_tasks_discussed] = data[:sent_comments].where(content_type: :discussed_in_class)

    summary_stats[:staff][data[:staff]][:tasks_awaiting_feedback_count] += tutorial_tasks.count
    summary_stats[:staff][data[:staff]][:weekly_engagements_count] += data[:weekly_engagements_count]
    summary_stats[:staff][data[:staff]][:weekly_module_assessments] += data[:weekly_module_assessments]
    summary_stats[:staff][data[:staff]][:oldest_task_days] = [
      summary_stats[:staff][data[:staff]][:oldest_task_days],
      data[:oldest_task_days]
    ].max

    row.replace(data)
  end

  def create_weekly_summary_notification(summary_stats)
    return unless NotificationSetting.for(user).weekly_summary_for?(unit)

    data = WeeklySummaryNotificationBuilder.for_staff(self, summary_stats)
    Notification.create_weekly_summary(recipient: user, unit: unit, data: data)
  end

  def ensure_valid_user_for_role
    if is_convenor?
      errors.add :user, 'must have a role that is able to administer units (request admin to adjust user role)' unless user.has_convenor_capability?
    else
      errors.add :user, 'must have a role that is able to teach units (request admin to adjust user role)' unless user.has_tutor_capability?
    end
  end

  def main_convenor_cant_be_observer
    if is_main_convenor? && observer_only
      errors.add(:observer_only, 'cannot be set for the main convenor')
    end
  end

  def is_main_convenor?
    id.present? && unit.main_convenor_id == id
  end

  def ensure_convenor
    errors.add(:user, 'must retain current role to administer units as they are currently the main contact for the unit') unless is_convenor?
  end

  def get_marking_sessions(start_date: nil, end_date: nil, timezone: nil)
    tz = Time.zone
    tz = ActiveSupport::TimeZone[timezone] if timezone

    end_date = if end_date.present?
                 tz.parse(end_date.to_s).end_of_day
               else
                 tz.today.end_of_day
               end

    start_date = if start_date.present?
                   tz.parse(start_date.to_s).beginning_of_day
                 else
                   (end_date - 7.days).beginning_of_day
                 end

    query = MarkingSession
            .where(user_id: user.id, unit_id: unit_id)
            .where(start_time: start_date..end_date)
            .order(:start_time)

    Entities::MarkingSessionEntity.represent(query).as_json
  end

  def get_marking_sessions_csv(start_date: nil, end_date: nil, timezone: nil)
    result = get_marking_sessions(start_date: start_date, end_date: end_date, timezone: timezone)

    tz = Time.zone
    tz = ActiveSupport::TimeZone[timezone] if timezone

    CSV.generate do |csv|
      # Add headers
      csv << [
        'Start Date',
        'Start Time',
        'End Date',
        'End Time',
        'Timezone',
        'Total Duration (m)',
        'Total Duration (h)',
        'Submissions Opened',
        'Comments Added',
        'Assessments Made',
        'During Tutorial'
      ]

      result.each do |row|
        start_time = row[:start_time].in_time_zone(tz)
        end_time   = row[:end_time].in_time_zone(tz)

        csv << [
          start_time.strftime('%Y-%m-%d %A'),
          start_time.strftime('%H:%M'),
          end_time.strftime('%Y-%m-%d %A'),
          end_time.strftime('%H:%M'),
          "#{tz.name} #{start_time.strftime('%:z')}",
          row[:duration_minutes],
          (row[:duration_minutes].to_f / 60).round(1),
          row[:submissions_opened],
          row[:comments_added],
          row[:assessments],
          row[:during_tutorial] ? 'TRUE' : 'FALSE'
        ]
      end
    end

  end

  def add_tutor_note(user, text, task_id = nil, reply_to_id = nil)
    text = text.strip
    return nil if user.nil? || text.nil? || text.empty?

    ln = tutor_notes.last

    # don't add if duplicate note
    return if ln && ln.user == user && ln.note == text

    note = TutorNote.create
    note.note = text
    note.user = user
    note.unit_role = self
    note.reply_to_id = reply_to_id
    note.task_id = task_id
    note.read_by_unit_role = false
    note.save!
    note
  end

  def should_moderate_task?(task)
    td = task.task_definition
    td_rep = TutorFeedbackScore.find_by(unit_role: self, task_definition: td)
    if td_rep.nil?
      td_rep = TutorFeedbackScore.create!({
                                            unit_role: self,
                                            task_definition: td,
                                            score: 50
                                          })
    end

    # We sample randomly during a task submission
    if rand(0..100) > td_rep.score
      return true
    end

    false
  end
end
