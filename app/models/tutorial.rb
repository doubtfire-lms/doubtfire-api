class Tutorial < ApplicationRecord
  # Model associations
  belongs_to :unit, optional: false # Foreign key
  belongs_to :unit_role, optional: true # Foreign key
  belongs_to :campus, optional: true
  belongs_to :room, optional: true
  belongs_to :tutorial_stream, optional: true

  has_one    :tutor, through: :unit_role, source: :user

  has_many   :groups, dependent: :restrict_with_exception
  has_many   :tutorial_enrolments, dependent: :destroy
  has_many   :tutorial_sessions, dependent: :destroy
  has_many   :projects, through: :tutorial_enrolments

  scope :timetabled, -> { joins(:tutorial_stream).merge(TutorialStream.timetable) }

  # Callbacks - methods called are private
  before_validation :match_room_to_location, if: -> { will_save_change_to_campus_id? || will_save_change_to_meeting_location? }
  before_destroy :can_destroy?, prepend: true

  validates :abbreviation, uniqueness: { scope: :unit,
                                         message: 'must be unique within the unit' }

  validates :duration_minutes, presence: true, numericality: { only_integer: true, greater_than: 0 }

  # Make sure that unit in tutorial and tutorial stream are consistent
  validate :unit_must_be_same
  validate :room_must_exist, if: :will_save_change_to_room_id?
  validate :room_on_tutorial_campus

  def unit_must_be_same
    if unit.present? and tutorial_stream.present? and !unit.eql? tutorial_stream.unit
      errors.add(:unit, "should be same as the unit in the associated tutorial stream")
    end
  end

  def self.default
    tutorial = new

    tutorial.unit_role_id     = -1
    tutorial.meeting_day      = 'Enter a regular meeting day.'
    tutorial.meeting_time     = 'Enter a regular meeting time.'
    tutorial.meeting_location = 'Enter a location.'
    tutorial.duration_minutes = 120

    tutorial
  end

  def duration_hours
    duration_minutes.to_f / 60
  end

  def self.find_by_user(user)
    Tutorial.joins(:tutor).where('user_id = :user_id', user_id: user.id)
  end

  def tutor
    unit_role.user unless unit_role.nil?
  end

  def name
    "#{meeting_day} #{meeting_time} (#{meeting_location})"
  end

  def change_tutor(new_tutor)
    # Get the unit role for current tutor
    assign_tutor(new_tutor)
  end

  def assign_tutor(tutor_user)
    # Create a role for the user if they're not already a tutor
    # TODO: Move creation to UnitRole and pass it approriate params
    tutor_unit_role = UnitRole.find_by(
      unit_id: unit_id,
      user_id: tutor_user.id
    )

    if tutor_unit_role && tutor_user.has_tutor_capability? && (tutor_unit_role.role == Role.tutor || tutor_unit_role.role == Role.convenor)
      self.unit_role = tutor_unit_role
      save
    end
    self
  end

  def num_students
    projects.where('enrolled = true').count
  end

  # Columns used to export and import tutorials via CSV
  # Tutorial streams are managed in their own CSV - see TutorialStream.csv_columns
  def self.csv_columns
    %w[abbreviation tutorial_stream meeting_day meeting_time meeting_location duration_minutes
       capacity tutor_username campus]
  end

  def self.to_csv(tutorials)
    CSV.generate do |csv|
      csv << csv_columns
      tutorials.each do |tutorial|
        csv << CsvHelper.escape_spreadsheet_formulas(tutorial.to_csv_row)
      end
    end
  end

  def to_csv_row
    [
      abbreviation,
      tutorial_stream&.abbreviation,
      meeting_day,
      meeting_time,
      meeting_location,
      duration_minutes,
      capacity,
      tutor&.username,
      campus&.abbreviation
    ]
  end

  private

  def match_room_to_location
    return if room_id && will_save_change_to_room_id?

    self.room = TutorialRoomMatch.new(campus, meeting_location).find
  end

  def room_must_exist
    # Serialize the assignment with room deletion while the tutorial is being saved.
    return if room_id.nil? || Room.lock.find_by(id: room_id)

    errors.add(:room, 'must exist')
  end

  def room_on_tutorial_campus
    return unless campus_id && room && room.building&.campus_id != campus_id

    errors.add(:room, 'must be on the tutorial campus')
  end

  def can_destroy?
    active_enrolment_count = num_students
    return true if active_enrolment_count == 0 && groups.count == 0

    errors.add :base, "Cannot delete tutorial with enrolments" if active_enrolment_count > 0
    errors.add :base, "Cannot delete tutorial with groups" if groups.count > 0
    throw :abort
  end
end
