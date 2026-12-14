class TeachingPeriod < ApplicationRecord
  # Relationships
  has_many :units, dependent: :restrict_with_exception
  has_many :breaks, dependent: :delete_all

  # Callbacks - methods called are private
  before_destroy :can_destroy?

  # Validations - methods called are private
  validates :period, length: { minimum: 1, maximum: 20, allow_blank: false }, uniqueness: { scope: :year,
                                                                                            message: "%{value} already exists in this year" }
  validates :year, length: { is: 4, allow_blank: false }, presence: true, numericality: { only_integer: true },
                   inclusion: { in: 2000..2999, message: "%{value} is not a valid year" }
  validates :start_date, presence: true
  validates :end_date, presence: true
  validates :last_teaching_date, presence: true
  validates :active_until, presence: true

  before_validation :default_last_teaching_date, on: :create
  before_validation :sync_last_teaching_date_with_end_date, on: :update

  validate :validate_end_date_after_start_date, :validate_last_teaching_date, :validate_active_until_after_end_date

  after_update :propogate_date_changes
  after_update :refresh_communication_schedule_caches, if: :saved_change_to_teaching_dates?
  after_update_commit :resume_module_progress, if: -> { saved_change_to_active_until? && active? && active_until_before_last_save <= Time.current }

  # Public methods

  def detailed_name
    "#{year} #{period}"
  end

  def add_break(start_date, number_of_days, campus_ids = [], label = nil, pause_week_count = nil)
    break_in_teaching_period = Break.new
    break_in_teaching_period.start_date = start_date
    break_in_teaching_period.number_of_days = number_of_days
    break_in_teaching_period.label = label
    break_in_teaching_period.teaching_period = self
    break_in_teaching_period.campus_ids = campus_ids || []
    break_in_teaching_period.pause_week_count = pause_week_count unless pause_week_count.nil?

    break_in_teaching_period.save!
    # add after save to ensure valid break
    self.breaks << break_in_teaching_period

    break_in_teaching_period
  end

  def update_break(id, start_date, number_of_days, campus_ids = nil, label = nil, pause_week_count = nil)
    break_in_teaching_period = breaks.find(id)

    if start_date.present?
      break_in_teaching_period.start_date = start_date
    end

    if number_of_days.present?
      break_in_teaching_period.number_of_days = number_of_days
    end

    break_in_teaching_period.label = label unless label.nil?

    break_in_teaching_period.campus_ids = campus_ids if campus_ids.present? || campus_ids == []

    break_in_teaching_period.pause_week_count = pause_week_count unless pause_week_count.nil?

    break_in_teaching_period.save!
    break_in_teaching_period
  end

  def breaks_for(campus)
    breaks.select { |teaching_break| teaching_break.applies_to?(campus) }
  end

  # Teaching periods stay active past their end date so that end of semester
  # marking can finish.
  def active?(date = Time.zone.now)
    active_until > date
  end

  def resume_module_progress
    units.active_for_modules.find_each(&:resume_module_progress)
  end

  # The breaks that pause the week count for the teaching period. Breaks without
  # this flag still extend deadlines, but the week number continues through them
  # so that it stays aligned across campuses.
  def week_pausing_breaks
    breaks.select(&:pause_week_count?)
  end

  def week_number(date)
    # Calcualte date offset, add 2 so 0-week offset is week 1 not week 0
    result = ((date - start_date) / 1.week).floor + 1

    for a_break in week_pausing_breaks do
      if date >= a_break.start_date
        # we are in or after the break, so calculated week needs to
        # be reduced by this break

        if date >= a_break.end_date
          # past the end of the break...
          result -= a_break.weeks_spanned
        elsif date == a_break.start_date
          # cant use standard calculation as this give 0 for this exact moment...
          result -= 1 if date >= a_break.first_monday
        elsif date >= a_break.first_monday
          # in break so partial reduction
          result -= ((date - a_break.first_monday) / 1.week).ceil
        end

        # for times just past the break but before start of next week...
        if date >= a_break.end_date && date < a_break.monday_after_break
          # Need to add 1 as we are now in a new week!
          result += 1
        end
      end
    end

    result
  end

  def date_for_week(num)
    num = num.floor

    # start by switching from 1 based to 0 based
    # week 1 is offset 0 weeks from the start
    num -= 1

    result = start_date + num.weeks

    # check breaks
    for a_break in week_pausing_breaks do
      if result >= a_break.start_date
        # we are in or after the break, so calculated date is
        # extended by the break period
        result += a_break.duration
      end
    end

    result
  end

  def date_for_week_and_day(week, day)
    return nil if week.nil? || day.nil?

    week_start = date_for_week(week)

    day_num = Date::ABBR_DAYNAMES.index day.titlecase
    return nil if day_num.nil?

    start_day_num = start_date.wday

    day_offset = day_num - start_day_num
    day_offset += 7 if day_offset.negative?

    result = week_start + day_offset.days

    for a_break in week_pausing_breaks do
      if result >= a_break.start_date && result < a_break.end_date
        # we are in or after the break, so calculated date is
        # extended by the break period
        result += a_break.duration
      end
    end

    result
  end

  def future_teaching_periods
    TeachingPeriod.where("start_date > :end_date", end_date: end_date)
  end

  def refresh_communication_schedule_caches
    CommunicationSetSchedule
      .joins(communication_set: :unit)
      .where(units: { teaching_period_id: id })
      .find_each(&:refresh_next_run_at!)
  end

  private

  def can_destroy?
    return true if units.count == 0

    errors.add :base, "Cannot delete teaching period with units"
    throw :abort
  end

  def validate_active_until_after_end_date
    if end_date.present? && active_until.present? && active_until < end_date
      errors.add(:active_until, "date should be after the End date")
    end
  end

  def validate_end_date_after_start_date
    if end_date.present? && start_date.present? && end_date < start_date
      errors.add(:end_date, "should be after the Start date")
    end
  end

  def default_last_teaching_date
    self.last_teaching_date ||= end_date&.to_date
  end

  def sync_last_teaching_date_with_end_date
    return unless will_save_change_to_end_date? && !will_save_change_to_last_teaching_date?
    return unless last_teaching_date == end_date_change_to_be_saved.first&.to_date

    self.last_teaching_date = end_date&.to_date
  end

  def validate_last_teaching_date
    return if start_date.blank? || end_date.blank? || last_teaching_date.blank?
    return if last_teaching_date.between?(start_date.to_date, end_date.to_date)

    errors.add(:last_teaching_date, 'must be between the start and end dates')
  end

  def propogate_date_changes
    return unless saved_change_to_start_date? || saved_change_to_end_date? || saved_change_to_last_teaching_date?

    units.each do |u|
      u.update!(start_date: start_date, end_date: end_date, last_teaching_date: last_teaching_date)
    end
  end

  def saved_change_to_teaching_dates?
    saved_change_to_start_date? || saved_change_to_end_date?
  end
end
