# MCP-only tools are deliberately separate from the chat assistant registry.
# Explicit read allowlists prevent new assistant write tools from becoming
# callable by a narrowly scoped credential.
class Mcp::Tools
  READ_SCOPE = "mcp:read"
  FULL_SCOPE = "read_write"
  SCOPES = [ FULL_SCOPE, READ_SCOPE, "transactions:categorise", "transactions:metadata",
    "transfers:write", "rules:write", "budgets:write" ].freeze
  READ_TOOLS = %w[get_transactions get_accounts get_categories get_merchants get_tags
    get_holdings get_balance_sheet get_income_statement get_recurring_transactions get_uncategorized_transactions
    get_rules get_rule_options preview_rule get_transfer_match_candidates].freeze

  STRING = { type: "string" }.freeze
  NULLABLE_STRING = { type: [ "string", "null" ] }.freeze
  PAGE = { type: "integer", minimum: 1 }.freeze
  FILTERS = {
    uncategorised: { type: "boolean" },
    updated_since: STRING.merge(description: "Inclusive ISO 8601 timestamp with timezone"),
    start_date: STRING, end_date: STRING, page: PAGE, cursor: STRING,
    page_size: PAGE.merge(maximum: 100)
  }.freeze
  TRANSACTION = {
    transaction_id: STRING,
    expected_updated_at: STRING.merge(description: "Exact updated_at from list_transactions; rejects stale writes")
  }.freeze
  CATEGORY = TRANSACTION.merge(category_id: NULLABLE_STRING).freeze
  METADATA = { name: STRING, notes: NULLABLE_STRING, tags: { type: "array", items: STRING } }.freeze

  def self.schema(properties, required = [])
    { type: "object", properties: properties, required: required, additionalProperties: false }
  end

  DEFINITIONS = {
    "list_transactions" => [ READ_SCOPE, "List accessible transactions with IDs, versions, optional uncategorised and updated_since filters, and pagination.", schema(FILTERS) ],
    "list_transaction_changes" => [ READ_SCOPE, "Coalesced current transaction states and deletion tombstones since an inclusive timestamp; use next_cursor to page. Deduplicate by ID and version.", schema({ since: STRING, cursor: STRING, page_size: PAGE.merge(maximum: 100) }, [ :since ]) ],
    "list_uncategorised_summary" => [ READ_SCOPE, "Group uncategorised transactions by account, merchant and currency. Income and expenses are separate positive totals.", schema(FILTERS.except(:uncategorised, :cursor)) ],
    "update_transaction_category" => [ "transactions:categorise", "Set or clear a category with optimistic concurrency. Null clears the category.", schema(CATEGORY, CATEGORY.keys) ],
    "update_transaction_merchant" => [ "transactions:metadata", "Set or clear a merchant with optimistic concurrency.", schema(TRANSACTION.merge(merchant_id: NULLABLE_STRING), TRANSACTION.keys + [ :merchant_id ]) ],
    "update_transaction_metadata" => [ "transactions:metadata", "Edit name, notes or tags (full list of tag IDs). Omitted fields are unchanged.", schema(TRANSACTION.merge(METADATA), TRANSACTION.keys) ],
    "bulk_update_transaction_categories" => [ "transactions:categorise", "Apply up to 100 category updates atomically. Defaults to dry run; any invalid or stale item aborts the entire batch. No audits on dry runs.", schema({ updates: { type: "array", minItems: 1, maxItems: 100, items: schema(CATEGORY, CATEGORY.keys) }, dry_run: { type: "boolean", default: true } }, [ :updates ]) ],
    "preview_transfer_match" => [ READ_SCOPE, "Validate two existing transactions as a transfer, without creating a counterpart or changing amounts. Returns a short-lived confirmation token.", schema({ transaction_ids: { type: "array", items: STRING, minItems: 2, maxItems: 2, uniqueItems: true } }, [ :transaction_ids ]) ],
    "confirm_transfer_match" => [ "transfers:write", "Confirm the exact existing pair from preview_transfer_match. Rejects changed transactions.", schema({ preview_token: STRING }, [ :preview_token ]) ],
    "get_budget_pace" => [ READ_SCOPE, "Read an existing budget's category actuals, allocation, rollovers and remaining amounts through as_of (YYYY-MM-DD; defaults to today).", schema({ as_of: STRING }) ],
    "preview_budget_allocation_changes" => [ READ_SCOPE, "Preview changes to existing category allocations without saving them.", schema({ month: STRING, categories: { type: "array", minItems: 1, maxItems: 100, items: schema({ category_id: STRING, amount: { type: "number", minimum: 0 } }, %i[category_id amount]) } }, [ :categories ]) ],
    "update_budget_allocation" => [ "budgets:write", "Apply only the allocation changes approved in a current preview token.", schema({ preview_token: STRING }, [ :preview_token ]) ]
  }.freeze

  def self.read_granted?(scopes)
    scopes.include?(FULL_SCOPE) || scopes.include?(READ_SCOPE)
  end

  def initialize(user, scopes)
    @user = user
    @scopes = scopes
  end

  def definitions
    legacy_tools.map do |klass|
      tool = klass.new(@user)
      description = if tool.name == "create_rule" && !@scopes.include?(FULL_SCOPE)
        "Save an inactive category-only rule, with its historical match preview. Activate it in Sure's Rules UI after review."
      else
        tool.description
      end
      { name: tool.name, description: description, inputSchema: tool.params_schema }
    end + permitted_definitions.map do |name, (_, description, input_schema)|
      { name: name, description: description, inputSchema: input_schema }
    end
  end

  def callable?(name)
    permitted_definitions.key?(name) || legacy_tools.any? { |klass| klass.name == name }
  end

  def call(name, arguments)
    raise Mcp::Reconciliation::Invalid.new("not_authorized", "Tool is not available.") unless callable?(name)
    raise Mcp::Reconciliation::Invalid.new("invalid_arguments", "Arguments must be an object.") unless arguments.is_a?(Hash)
    if permitted_definitions.key?(name)
      schema = DEFINITIONS.fetch(name).last
      validate_keys!(arguments, schema)
    end

    reconcile = Mcp::Reconciliation.new(@user)
    case name
    when "list_transactions" then reconcile.list(arguments)
    when "list_transaction_changes" then reconcile.changes(arguments)
    when "list_uncategorised_summary" then reconcile.summary(arguments)
    when "update_transaction_category" then reconcile.update(name, arguments, fields: %w[category_id])
    when "update_transaction_merchant" then reconcile.update(name, arguments, fields: %w[merchant_id])
    when "update_transaction_metadata" then reconcile.update(name, arguments, fields: METADATA.keys.map(&:to_s))
    when "bulk_update_transaction_categories"
      dry_run = arguments.fetch("dry_run", true)
      unless [ true, false ].include?(dry_run)
        raise Mcp::Reconciliation::Invalid.new("invalid_arguments", "dry_run must be a boolean.")
      end
      reconcile.bulk(name, arguments["updates"], fields: %w[category_id], dry_run: dry_run)
    when "preview_transfer_match" then Mcp::TransferMatch.new(@user).preview(arguments)
    when "confirm_transfer_match" then Mcp::TransferMatch.new(@user).confirm(arguments)
    when "get_budget_pace" then Mcp::BudgetAllocation.new(@user).pace(arguments)
    when "preview_budget_allocation_changes" then Mcp::BudgetAllocation.new(@user).preview(arguments)
    when "update_budget_allocation" then Mcp::BudgetAllocation.new(@user).update(arguments)
    when "create_rule" then create_rule(arguments)
    else
      call_legacy(name, arguments)
    end
  rescue Mcp::Reconciliation::Invalid => e
    { success: false, error: e.code, message: e.message }
  end

  private
    # Preserve the assistant's worker routing and no-route fallback when
    # invoking legacy AI-backed tools.
    def call_legacy(name, arguments)
      klass = legacy_tools.find { |tool| tool.name == name }
      if klass.ai_feature && Ai.available?(klass.ai_feature, family: @user.family, user: @user)
        Ai::ToolJob.run(klass, @user, arguments)
      else
        klass.new(@user).call(arguments)
      end
    end

    def legacy_tools
      @legacy_tools ||= build_legacy_tools
    end

    def build_legacy_tools
      return [] unless self.class.read_granted?(@scopes)

      classes = Assistant.function_classes(@user)
      classes = classes.reject { |klass| klass.name == "create_rule" } if @user.guest?
      return classes if @scopes.include?(FULL_SCOPE)

      classes.select do |klass|
        READ_TOOLS.include?(klass.name) ||
          (klass.name == "create_rule" && @scopes.include?("rules:write") && !@user.guest?)
      end
    end

    def permitted_definitions
      return {} unless self.class.read_granted?(@scopes)

      DEFINITIONS.select do |_, (scope, _, _)|
        next false if scope == "budgets:write" && @user.guest?
        @scopes.include?(FULL_SCOPE) || @scopes.include?(scope)
      end
    end

    def validate_keys!(arguments, schema)
      if (arguments.keys - schema[:properties].keys.map(&:to_s)).any? ||
          (schema[:required].map(&:to_s) - arguments.keys).any?
        raise Mcp::Reconciliation::Invalid.new("invalid_arguments", "Missing required or unexpected arguments.")
      end
    end

    def create_rule(arguments)
      if @user.guest?
        raise Mcp::Reconciliation::Invalid.new("not_authorized", "Guests cannot create rules.")
      end
      unless @scopes.include?(FULL_SCOPE)
        actions = arguments["actions"]
        unless actions.is_a?(Array) && actions.all? { |action| action.is_a?(Hash) && action["action_type"] == "set_transaction_category" }
          raise Mcp::Reconciliation::Invalid.new("invalid_rule", "Scoped rule creation supports category actions only.")
        end
      end

      failure = nil
      Rule.transaction(requires_new: true) do
        result = Assistant::Function::CreateRule.new(@user).call(arguments)
        # A failed preview must not leave an unaudited rule behind.
        if result[:success]
          result[:message] = "Rule saved inactive. Review and activate it in Sure's Rules UI." unless @scopes.include?(FULL_SCOPE)
          result.merge(before: nil, after: result[:rule], audit_id: Mcp::Audit.record!(
            user: @user, tool: "create_rule", before: {}, after: result[:rule]))
        else
          failure = result
          raise ActiveRecord::Rollback
        end
      end || failure
    end
end
