# Who is viewing or typing on a task. Only staff receive the stream, so students never
# see staff activity, and admins without a role in the unit never announce themselves.
class TaskPresenceChannel < ApplicationCable::Channel
  include AuthorisationHelpers

  def self.stream_name(project_id, task_definition_id)
    "task_presence:#{project_id}:#{task_definition_id}"
  end

  def subscribed
    @project = Project.find_by(id: params[:project_id])
    @task_definition = @project&.unit&.task_definitions&.find_by(id: params[:task_definition_id])

    return reject unless @task_definition && authorise?(current_user, @project, :get)

    stream_from self.class.stream_name(@project.id, @task_definition.id) if watcher?
  end

  def unsubscribed
    announce('left')
  end

  def viewing
    announce('viewing')
  end

  def typing
    announce('typing')
  end

  def stopped_typing
    announce('stopped_typing')
  end

  # A staff member who just arrived asks everyone else to announce themselves now
  def hello
    return unless watcher?

    stream_names.each { |stream| ActionCable.server.broadcast(stream, { type: 'hello' }) }
  end

  private

  def unit_role
    @unit_role ||= @project.unit.role_for(current_user)
  end

  def unit_staff?
    [Role.convenor, Role.tutor].include?(unit_role)
  end

  def watcher?
    unit_staff? || current_user.has_admin_capability?
  end

  def announcer?
    unit_staff? || unit_role == Role.student
  end

  def announce(type)
    return unless @project && announcer?

    message = { type: type, user: presence_user }
    stream_names.each { |stream| ActionCable.server.broadcast(stream, message) }
  end

  def presence_user
    {
      id: current_user.id,
      first_name: current_user.first_name,
      last_name: current_user.last_name,
      nickname: current_user.nickname,
      email: current_user.email,
      staff: unit_staff?
    }
  end

  # Group members share comments, so activity shows on every member's task
  def stream_names
    @stream_names ||= begin
      task = @project.tasks.find_by(task_definition_id: @task_definition.id)
      projects = task&.group_submission ? task.group_submission.tasks.map(&:project_id) : [@project.id]
      projects.uniq.map { |project_id| self.class.stream_name(project_id, @task_definition.id) }
    end
  end
end
