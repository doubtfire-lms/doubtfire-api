require 'grape'

class ProgramsApi < Grape::API
  helpers AuthenticationHelpers
  helpers AuthorisationHelpers

  before { authenticated? }

  helpers do
    def managed_unit(id)
      unit = Unit.find(id)
      error!({ error: 'You must be a convenor of this Unit.' }, 403) unless authorise?(current_user, unit, :employ_staff)
      error!({ error: 'Learning modules cannot participate in Programs.' }, 422) if unit.learning_module?
      unit
    end

    def managed_program
      unit = managed_unit(params[:id])
      error!({ error: 'Select a Program.' }, 422) unless unit.program_definition_id?
      unit
    end

    def available_children(program)
      units = Unit.where(learning_module: false, program_definition_id: nil, program_id: nil, archived: false)
      unless current_user.has_admin_capability?
        units = units.where(id: current_user.unit_roles.where(role_id: Role.convenor_id, observer_only: false).select(:unit_id))
      end
      ProgramLink.same_semester(units, program).order(:code, :start_date)
    end

    def unit_summary(unit)
      unit.slice(:id, :name, :code, :start_date)
    end

    def settings(unit)
      result = { id: unit.id, parent: unit.program && unit_summary(unit.program),
                 definition: unit.program_definition&.slice(:id, :name) }
      return result unless unit.program_definition_id?

      children = unit.child_units.order(:code).index_by(&:id)
      result.merge(children: children.values.map { |child| unit_summary(child) },
                   available: available_children(unit).map { |child| unit_summary(child) },
                   rules: unit.group_sets.includes(:groups, :program_group_rule).map do |set|
                     rule = set.program_group_rule
                     set.slice(:id, :name).merge(
                       groups: set.groups.map { |group| group.slice(:id, :name) },
                       unassigned: rule ? unassigned_units(set, children) : [],
                       enabled: rule.present?, initial_group_id: rule&.initial_group_id,
                       advance_from_id: rule&.advance_from_id, advance_to_id: rule&.advance_to_id
                     )
                   end)
    end

    def unassigned_units(set, children)
      ProgramMembership.unassigned_counts(set).filter_map do |id, count|
        child = children[id]
        { id: id, code: child.code, count: count } if child && authorise?(current_user, child, :get_students)
      end
    end
  end

  desc 'Get the Program settings for a teaching Unit'
  get '/programs/:id' do
    settings(managed_unit(params[:id]))
  end

  desc 'Make a teaching Unit the first semester of a Program'
  post '/programs/:id' do
    unit = managed_unit(params[:id])
    unit.with_lock do
      if unit.program_id? || unit.program_definition_id? || unit.task_definitions.where.not(module_task_definition_id: nil).exists?
        error!({ error: 'Choose an independent Unit without learning module placements.' }, 422)
      end
      unit.update!(program_definition: ProgramDefinition.create!(name: unit.name))
    end
    settings(unit)
  end

  desc 'Link a Unit and copy Program configuration'
  post '/programs/:id/children/:child_id' do
    program = managed_program
    ProgramLink.new(program, managed_unit(params[:child_id])).link!
    settings(program.reload)
  end

  desc 'Detach a Unit and retain all local copies'
  delete '/programs/:id/children/:child_id' do
    program = managed_program
    ProgramLink.new(program, managed_unit(params[:child_id])).unlink!
    settings(program.reload)
  end

  desc 'Configure membership restoration and progression on enrolment'
  params do
    optional :initial_group_id, type: Integer
    optional :advance_from_id, type: Integer
    optional :advance_to_id, type: Integer
  end
  put '/programs/:id/rules/:set_id' do
    program = managed_program
    program.with_lock do
      set = program.group_sets.find(params[:set_id])
      rule = set.program_group_rule || set.build_program_group_rule
      %i[initial_group advance_from advance_to].each do |field|
        id = params[:"#{field}_id"]
        rule.public_send(:"#{field}=", id && set.groups.find(id))
      end
      rule.save!
      program.child_units.find_each do |child|
        child.projects.where(enrolled: true).find_each do |project|
          ProgramMembership.new(program, rule, project.user).apply!(project)
        end
      end
    end
    settings(program.reload)
  end

  desc 'Combine the ordinary inboxes the current staff member can open'
  params do
    optional :my_students_only, type: Boolean, default: false
  end
  get '/programs/:id/inbox' do
    program = Unit.where.not(program_definition_id: nil).find(params[:id])
    error!({ error: 'You cannot view this Program inbox.' }, 403) unless authorise?(current_user, program, :get_students)

    children = program.child_units.select { |child| authorise?(current_user, child, :get_students) }
    children << program if program.projects.where(enrolled: true).exists?
    ProgramInbox.new(current_user, params[:my_students_only]).list(children)
  end
end
