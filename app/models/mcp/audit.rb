class Mcp::Audit < ApplicationRecord
  self.table_name = "mcp_audits"

  belongs_to :family
  belongs_to :user, optional: true

  def self.record!(user:, tool:, before:, after:)
    create!(family: user.family, user: user, tool: tool, before_values: before, after_values: after).id
  end
end
