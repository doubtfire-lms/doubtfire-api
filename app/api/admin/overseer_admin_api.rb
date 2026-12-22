require 'grape'
require 'sidekiq/api'

module Admin
  class OverseerAdminApi < Grape::API
    helpers AuthenticationHelpers
    helpers AuthorisationHelpers
    helpers SidekiqHelper

    before do
      authenticated?
    end

    desc 'Add an overseer image'
    params do
      requires :overseer_image, type: Hash do
        requires :name, type: String,  desc: 'The name to display for this image'
        requires :tag,  type: String,  desc: 'The tag used to receive from container repo'
      end
    end
    post '/admin/overseer_images' do
      unless authorise? current_user, User, :admin_overseer
        error!({ error: 'Not authorised to create overseer images' }, 403)
      end
      unless Doubtfire::Application.config.overseer_enabled
        error!({ error: 'Overseer is not enabled. Enable Overseer before updating settings.' }, 403)
      end
      overseer_image_params = ActionController::Parameters.new(params)
                                                          .require(:overseer_image)
                                                          .permit(:name,
                                                                  :tag)

      result = OverseerImage.create!(overseer_image_params)

      if result.nil?
        error!({ error: 'No overseer image added' }, 403)
      else
        present result, with: Entities::OverseerImageEntity
      end
    end

    desc 'Update an overseer image'
    params do
      requires :overseer_image, type: Hash do
        optional :name, type: String,  desc: 'The name of the overseer image'
        optional :tag,  type: String,  desc: 'The tag used to receive from container repo'
      end
    end
    put '/admin/overseer_images/:id' do
      unless authorise? current_user, User, :admin_overseer
        error!({ error: 'Not authorised to update an overseer image' }, 403)
      end
      unless Doubtfire::Application.config.overseer_enabled
        error!({ error: 'Overseer is not enabled. Enable Overseer before updating settings.' }, 403)
      end

      overseer_image = OverseerImage.find(params[:id])

      overseer_image_params = ActionController::Parameters.new(params)
                                                          .require(:overseer_image)
                                                          .permit(:name,
                                                                  :tag)

      # Clear image status and text when updating
      overseer_image_params[:pulled_image_status] = nil
      overseer_image_params[:pulled_image_text] = nil
      overseer_image_params[:last_pulled_date] = nil

      overseer_image.update!(overseer_image_params)
      present overseer_image, with: Entities::OverseerImageEntity
    end

    desc 'Delete an overseer image'
    delete '/admin/overseer_images/:id' do
      unless authorise? current_user, User, :admin_overseer
        error!({ error: 'Not authorised to delete an overseer image' }, 403)
      end

      overseer_image = OverseerImage.find(params[:id])
      overseer_image.destroy
      error!({ error: overseer_image.errors.full_messages.last }, 403) unless overseer_image.destroyed?

      present overseer_image.destroyed?, with: Grape::Presenters::Presenter
    end

    desc 'Get all overseer images'
    get '/admin/overseer_images' do
      unless authorise? current_user, User, :use_overseer
        error!({ error: 'Not authorised to get overseer images' }, 403)
      end

      if Doubtfire::Application.config.overseer_enabled
        present OverseerImage.all, with: Entities::OverseerImageEntity
      else
        present [], with: Grape::Presenters::Presenter
      end
    end

    desc 'Get all overseer images'
    get '/admin/overseer_images/:id' do
      unless authorise? current_user, User, :use_overseer
        error!({ error: 'Not authorised to get overseer images' }, 403)
      end

      if Doubtfire::Application.config.overseer_enabled
        present OverseerImage.find(params[:id]), with: Entities::OverseerImageEntity
      else
        present [], with: Grape::Presenters::Presenter
      end
    end

    desc 'Get overseer image by id and pull image'
    put '/admin/overseer_images/:id/pull_image' do
      unless authorise? current_user, User, :admin_overseer
        error!({ error: 'Not authorised to pull an overseer image' }, 403)
      end
      unless Doubtfire::Application.config.overseer_enabled
        error!({ error: 'Overseer is not enabled. Enable Overseer before updating settings.' }, 403)
      end

      overseer_image = OverseerImage.find(params[:id])

      job_id = PullDockerImageJob.perform_async(overseer_image.id)
      job = setup_job(job_id)

      present job, with: Entities::SidekiqJobEntity
    end

    desc 'Get available space'
    get '/admin/disk_space' do
      unless authorise? current_user, User, :use_overseer
        error!({ error: 'Not authorised to get disk space' }, 403)
      end

      unless Doubtfire::Application.config.disk_space_endpoint_enabled
        error!({ error: 'Not authorised to get disk space' }, 403)
      end

      stat = Sys::Filesystem.stat("/")
      free_bytes = stat.block_size * stat.blocks_available
      free_gb = free_bytes.to_f / 1024 / 1024 / 1024

      present free_gb.round(2), with: Grape::Presenters::Presenter
    rescue Sys::Filesystem::Error => e
      error!({ error: "Filesystem stat failed", detail: e.message }, 500)
    end

    desc 'Get basic institution statistics'
    get '/admin/statistics' do
      unless authorise? current_user, User, :admin_overseer
        error!({ error: 'Not authorised to view institution statistics' }, 403)
      end

      now = Time.current
      activity_windows = {
        fiveMinutes: 5.minutes,
        fifteenMinutes: 15.minutes,
        thirtyMinutes: 30.minutes,
        oneHour: 1.hour,
        twentyFourHours: 24.hours,
        sevenDays: 7.days
      }

      active_users = activity_windows.transform_values do |duration|
        User.where(last_access_at: (now - duration)..).count
      end

      disk_space_gb = nil
      student_work_storage = nil
      student_work_usage = nil
      if Doubtfire::Application.config.disk_space_endpoint_enabled
        begin
          stat = Sys::Filesystem.stat('/')
          disk_space_gb = (stat.block_size * stat.blocks_available).to_f / 1024 / 1024 / 1024
        rescue Sys::Filesystem::Error
          disk_space_gb = nil
        end

        begin
          stat = Sys::Filesystem.stat(Doubtfire::Application.config.student_work_dir)
          # Filesystem block counts use the fragment size, which can differ from the I/O block size.
          student_work_storage = {
            usedGb: ((stat.blocks - stat.blocks_free) * stat.fragment_size).to_f / 1024 / 1024 / 1024,
            totalGb: (stat.blocks * stat.fragment_size).to_f / 1024 / 1024 / 1024
          }.transform_values { |gb| gb.round(2) }
        rescue Sys::Filesystem::Error
          student_work_storage = nil
        end

        student_work_usage = CalculateStudentWorkUsageJob.cached
      end

      sidekiq_stats = begin
        active_jobs = Sidekiq::WorkSet.new.map do |_process_id, _thread_id, work|
          { jobClass: work.job.display_class, queue: work.queue }
        end
        queues = Sidekiq::Queue.all.map do |queue|
          { name: queue.name, size: queue.size }
        end

        { activeJobs: active_jobs, queuedJobs: queues.sum { |queue| queue[:size] }, queues: queues }
      rescue StandardError => e
        Rails.logger.warn("Could not read Sidekiq statistics: #{e.class}: #{e.message}")
        nil
      end

      queued_projects, claimed_projects = Project.where(compile_portfolio: true)
                                                 .pick(Arel.sql('COUNT(*)'), Arel.sql('COUNT(portfolio_generation_pid)'))

      present({
                activeUsers: active_users,
                totalUsers: User.count,
                diskSpaceGb: disk_space_gb&.round(2),
                studentWorkStorage: student_work_storage,
                studentWorkUsage: student_work_usage,
                sidekiq: sidekiq_stats,
                portfolioCompilation: {
                  queuedProjects: queued_projects,
                  waitingProjects: queued_projects - claimed_projects,
                  claimedProjects: claimed_projects
                }
              }, with: Grape::Presenters::Presenter)
    end

    desc 'Get tutorials of active units in a current teaching period, placed in the given week'
    params do
      optional :week_start, type: Date, desc: 'Any date in the week to place the tutorials in'
    end
    get '/admin/timetable' do
      unless authorise? current_user, User, :admin_units
        error!({ error: 'Not authorised to view the tutorial timetable' }, 403)
      end

      now = Time.current
      week_start = (params[:week_start] || Date.current).beginning_of_week

      tutorials = Tutorial.joins(unit: :teaching_period)
                          .where(units: { active: true })
                          .where('teaching_periods.start_date <= :now AND teaching_periods.end_date >= :now', now: now)
                          .includes(:campus, unit: { teaching_period: :breaks }, unit_role: :user)

      timetable = tutorials.map do |tutorial|
        teaching_period = tutorial.unit.teaching_period
        timezone = tutorial.campus&.timezone.present? ? ActiveSupport::TimeZone[tutorial.campus.timezone] : Time.zone
        wday = Date::DAYNAMES.index { |day| day[0, 3].casecmp?(tutorial.meeting_day.to_s.strip[0, 3]) }

        # Meeting times are free text in the campus's zone, so some may not parse
        start_at = begin
          timezone.parse("#{week_start + ((wday - 1) % 7)} #{tutorial.meeting_time}") if wday && tutorial.meeting_time.present?
        rescue ArgumentError
          nil
        end

        # Breaks cover calendar days in the tutorial's campus timezone.
        if start_at
          teaching_break = teaching_period.breaks_for(tutorial.campus).find do |candidate|
            (candidate.start_date.to_date...candidate.end_date.to_date).cover?(start_at.to_date)
          end
        end

        {
          id: tutorial.id,
          unitId: tutorial.unit_id,
          unitCode: tutorial.unit.code,
          unitName: tutorial.unit.name,
          teachingPeriod: "#{teaching_period.period} #{teaching_period.year}",
          breakLabel: teaching_break && (teaching_break.label.presence || 'Teaching period break'),
          abbreviation: tutorial.abbreviation,
          meetingDay: tutorial.meeting_day,
          meetingTime: tutorial.meeting_time,
          meetingLocation: tutorial.meeting_location,
          durationMinutes: tutorial.duration_minutes,
          campus: tutorial.campus&.abbreviation,
          campusName: tutorial.campus&.name,
          timezone: timezone.tzinfo.name,
          tutorName: tutorial.unit_role&.user&.name,
          startAt: start_at&.iso8601,
          endAt: start_at && (start_at + tutorial.duration_minutes.minutes).iso8601
        }
      end

      present timetable, with: Grape::Presenters::Presenter
    end
  end
end
