module Entities
  class SidekiqJobEntity < Grape::Entity
    expose :jid, as: :id
    expose :status
    expose :pct_complete
    expose :message

    expose :at, as: :processed_count
    expose :total, as: :total_count
    expose :created_at do |job|
      job[:enqueued_at] || job[:working_at] || job[:started_at]
    end

    expose :updated_at do |job|
      job[:updated_at] || job[:update_time]
    end

    expose :worker, as: :job_class

    expose :result
  end
end
