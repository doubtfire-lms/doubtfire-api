# Limit the write exception to the current execution context and restore
# the previous value on failures and nested saves.
class ProgramSyncContext < ActiveSupport::CurrentAttributes
  attribute :copying, :assigning_groups
end
