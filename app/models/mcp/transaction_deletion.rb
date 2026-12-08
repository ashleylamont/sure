class Mcp::TransactionDeletion < ApplicationRecord
  self.table_name = "mcp_transaction_deletions"

  belongs_to :family
  belongs_to :account
end
