class CreateMcpAudits < ActiveRecord::Migration[8.1]
  def change
    create_table :mcp_audits, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, type: :uuid, foreign_key: { on_delete: :nullify }
      t.string :tool, null: false
      t.jsonb :before_values, null: false
      t.jsonb :after_values, null: false
      t.timestamps
    end
    add_index :mcp_audits, [ :family_id, :created_at ]

    create_table :mcp_transaction_deletions, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :account, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.uuid :transaction_id, null: false
      t.datetime :created_at, null: false
    end
    add_index :mcp_transaction_deletions, [ :family_id, :created_at ], name: "index_mcp_deletions_on_family_and_created_at"
    add_index :entries, :updated_at
    add_index :transactions, :updated_at
  end
end
