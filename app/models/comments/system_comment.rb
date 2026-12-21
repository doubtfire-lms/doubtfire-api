class SystemComment < TaskComment
  # Keep the text content type so existing clients can display the message.
  validates :source, presence: true
  validate { errors.add(:user, 'must be the system author') unless user&.system? }
end
