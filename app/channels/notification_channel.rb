class NotificationChannel < ApplicationCable::Channel
  def self.stream_name(user_id)
    "notifications:#{user_id}"
  end

  # Tells each recipient's open tabs to refetch their unread count
  def self.broadcast_unread_count_changed(recipient_ids)
    broadcast_event(recipient_ids, 'unread_count_changed')
  end

  def self.broadcast_tutorial_reminders_changed(user_id)
    broadcast_event(user_id, 'tutorial_reminders_changed')
  end

  def self.broadcast_event(recipient_ids, event)
    return unless Doubtfire::Application.config.cable_live_updates

    ids = Array(recipient_ids).compact.uniq
    return if ids.empty?

    # Wait for any open transaction so the refetch sees the committed count
    ActiveRecord.after_all_transactions_commit do
      ids.each { |id| ActionCable.server.broadcast(stream_name(id), { event: event }) }
    rescue StandardError => e
      # A failed broadcast must not fail the request or job that changed the notifications
      Rails.logger.error("NotificationChannel broadcast failed for users #{ids.join(',')}: #{e.message}")
    end
  end
  private_class_method :broadcast_event

  def subscribed
    stream_from self.class.stream_name(current_user.id)
  end
end
