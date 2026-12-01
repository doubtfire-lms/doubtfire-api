class NotificationChannel < ApplicationCable::Channel
  def self.stream_name(user_id)
    "notifications:#{user_id}"
  end

  # A failed broadcast must not fail the request or job that created the notification
  def self.broadcast_created(notification)
    ActionCable.server.broadcast(stream_name(notification.recipient_id), { event: 'notification_created' })
  rescue StandardError => e
    Rails.logger.error("NotificationChannel broadcast failed for notification #{notification.id}: #{e.message}")
  end

  def subscribed
    stream_from self.class.stream_name(current_user.id)
  end
end
