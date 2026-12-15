require 'test_helper'

class TutorialQueueEntryTest < ActiveSupport::TestCase
  setup do
    tutorial = FactoryBot.create(:tutorial)
    travel_to TutorialTimetable::Schedule.new(tutorial).starts_at
    @tutor = FactoryBot.create(:user, :tutor)
    tutorial.unit.employ_staff(@tutor, Role.tutor)
    @other_tutor = tutorial.unit.convenors.first.user
    @session = TutorialSession.start!(tutorial: tutorial, user: @tutor)
    TutorialSession.start!(tutorial: tutorial, user: @other_tutor)
    @student = FactoryBot.create(:user, :student)
    @participant = @session.tutorial_session_participants.create!(user: @student, role: :student)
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
    entry = enqueue
    assert entry.claim(@tutor)
    assert_raises(ActiveRecord::RecordNotUnique) { enqueue(tutor: @tutor) }

    assert entry.resolve(@tutor)
    assert entry.resolved?
    assert_equal @tutor, entry.claimed_by
    assert enqueue.waiting?
  end

  def test_closure_preserves_a_claim_for_later_resolution
    entry = enqueue
    assert entry.claim(@tutor)
    ends_at = @session.schedule.ends_at
    travel_to ends_at + 5.minutes
    @session.close!

    assert_equal ends_at, @session.closed_at
    assert entry.reload.claimed?
    assert entry.resolve(@tutor)
    assert entry.resolved?
  end

  private

  def enqueue(**attributes)
    @session.tutorial_queue_entries.create!({ tutorial_session_participant: @participant, queued_by: @student }.merge(attributes))
  end
end
