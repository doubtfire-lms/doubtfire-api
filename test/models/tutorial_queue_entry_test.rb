require 'test_helper'

class TutorialQueueEntryTest < ActiveSupport::TestCase
  setup do
    tutorial = FactoryBot.create(:tutorial)
    travel_to TutorialTimetable::Schedule.new(tutorial).starts_at
    @tutor = FactoryBot.create(:user, :tutor)
    tutorial.unit.employ_staff(@tutor, Role.tutor)
    @other_tutor = tutorial.unit.convenors.first.user
    @session = TutorialSession.start!(tutorial: tutorial, user: @tutor)
    @session.update!(started_at: Time.current)
    TutorialSession.start!(tutorial: tutorial, user: @other_tutor)
    @tutor_participant = @session.tutorial_session_participants.tutor.find_by!(user: @tutor)
    @participant = add_student
  end

  def test_only_one_tutor_can_claim_a_shared_entry
    entry = enqueue
    other_view = TutorialQueueEntry.find(entry.id)

    assert entry.claim(@tutor)
    assert entry.claimed?
    assert_equal @tutor, entry.claimed_by
    assert_not other_view.claim(@other_tutor)
    assert_equal @tutor, other_view.reload.claimed_by
  end

  def test_releasing_a_tutor_entry_keeps_its_lane_and_queue_position
    @tutor_participant.set_personal_queue_open!(true)
    entry = enqueue(tutor: @tutor, source: :tutor, queued_by: @tutor, note: 'Follow up on feedback')
    original_time = entry.reload.queued_at

    assert_not entry.claim(@other_tutor)
    assert entry.claim(@tutor)
    assert_not entry.release(@other_tutor)
    assert entry.release(@tutor)
    assert entry.waiting?
    assert_equal @tutor, entry.tutor
    assert_equal original_time, entry.queued_at
    assert_nil entry.claimed_by
    assert_equal 'Follow up on feedback', entry.note
  end

  def test_a_student_can_join_again_after_the_open_entry_is_resolved
    @tutor_participant.set_personal_queue_open!(true)
    entry = enqueue
    assert entry.claim(@tutor)
    assert_raises(ActiveRecord::RecordNotUnique) { enqueue(tutor: @tutor) }

    assert entry.resolve(@tutor)
    assert entry.resolved?
    assert_equal @tutor, entry.claimed_by
    assert enqueue.waiting?
  end

  def test_closing_a_personal_queue_keeps_claimed_and_waiting_students_and_blocks_new_joins
    @tutor_participant.set_personal_queue_open!(true)
    claimed = enqueue(tutor: @tutor)
    waiting = enqueue(tutor: @tutor, participant: add_student)
    newcomer = add_student
    assert claimed.claim(@tutor)

    @tutor_participant.set_personal_queue_open!(false)

    assert claimed.reload.claimed?
    assert_equal @tutor, claimed.claimed_by
    assert_equal @tutor, claimed.tutor
    assert waiting.reload.waiting?
    assert_equal @tutor, waiting.tutor
    error = assert_raises(ActiveRecord::RecordInvalid) { enqueue(tutor: @tutor, participant: newcomer) }
    assert_includes error.record.errors[:tutor], 'personal queue is closed'
    assert enqueue(participant: newcomer).waiting?
    assert claimed.resolve(@tutor)
    assert waiting.claim(@tutor)
  end

  def test_leaving_moves_two_waiting_students_to_the_global_queue_in_order
    @tutor_participant.set_personal_queue_open!(true)
    first = enqueue(tutor: @tutor, queued_at: 2.seconds.ago)
    second = enqueue(tutor: @tutor, participant: add_student, queued_at: 1.second.ago)
    original_times = [first.reload.queued_at, second.reload.queued_at]

    @session.leave!(@tutor)

    global_queue = @session.tutorial_queue_entries.waiting.where(tutor_id: nil).in_queue_order
    assert_equal [first.id, second.id], global_queue.pluck(:id)
    assert_equal original_times, global_queue.pluck(:queued_at)
    assert_not @tutor_participant.reload.personal_queue_open?
  end

  def test_leaving_returns_a_claimed_personal_entry_to_the_global_queue
    @tutor_participant.set_personal_queue_open!(true)
    entry = enqueue(tutor: @tutor)
    original_time = entry.reload.queued_at
    assert entry.claim(@tutor)

    @session.leave!(@tutor)
    assert entry.reload.waiting?
    assert_nil entry.tutor
    assert_nil entry.claimed_by
    assert_nil entry.claimed_at
    assert_equal original_time, entry.queued_at
    assert_not entry.claim(@tutor)
    assert entry.claim(@other_tutor)
  end

  def test_leaving_returns_a_claimed_global_entry_to_waiting
    entry = enqueue
    assert entry.claim(@tutor)

    @session.leave!(@tutor)
    assert entry.reload.waiting?
    assert_nil entry.claimed_by
    assert entry.claim(@other_tutor)
  end

  def test_students_cannot_enter_either_queue_before_a_tutor_starts_the_tutorial
    @session.update!(started_at: nil)
    @tutor_participant.set_personal_queue_open!(true)

    [nil, @tutor].each do |tutor|
      error = assert_raises(ActiveRecord::RecordInvalid) { enqueue(tutor: tutor) }
      assert_includes error.record.errors[:tutorial_session], 'queue is closed'
    end
  end

  def test_students_cannot_enter_either_queue_at_the_scheduled_end
    @tutor_participant.set_personal_queue_open!(true)
    travel_to @session.schedule.ends_at

    [nil, @tutor].each do |tutor|
      error = assert_raises(ActiveRecord::RecordInvalid) { enqueue(tutor: tutor) }
      assert_includes error.record.errors[:tutorial_session], 'queue is closed'
    end
  end

  def test_claim_can_be_resolved_after_the_scheduled_end
    entry = enqueue
    assert entry.claim(@tutor)
    ends_at = @session.schedule.ends_at
    travel_to ends_at + 5.minutes

    assert_not @session.queue_open?
    assert entry.reload.claimed?
    assert entry.resolve(@tutor)
    assert entry.resolved?
  end

  private

  def add_student
    @session.tutorial_session_participants.create!(user: FactoryBot.create(:user, :student), role: :student)
  end

  def enqueue(participant: @participant, **attributes)
    @session.tutorial_queue_entries.create!({ tutorial_session_participant: participant, queued_by: participant.user }.merge(attributes))
  end
end
