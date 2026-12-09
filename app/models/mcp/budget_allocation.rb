class Mcp::BudgetAllocation
  include Assistant::Function::MonthResolvable

  def initialize(user)
    @user = user
    @family = user.family
    @token = Mcp::PreviewToken.new(user, "budget-allocation")
  end

  def pace(params)
    as_of = params.key?("as_of") ? Date.iso8601(params["as_of"]) : Date.current
    budget = find_budget(as_of)
    # Refresh the materialized carry just as the budget screen does, without
    # persisting any changes from a read-only tool.
    result = nil
    Budget.transaction(requires_new: true) do
      Budget::RolloverCalculator.new(family: family, user: budget.user).recompute!
      budget.reload
      budget.current_user = @user
      budget.actuals_through = as_of
      rows = budget.budget_categories.to_a + [ budget.uncategorized_budget_category ]
      result = { success: true, as_of: as_of.iso8601, currency: family.currency,
        period: { start_date: budget.start_date, end_date: budget.end_date },
        elapsed_days: (as_of - budget.start_date).to_i + 1,
        period_days: (budget.end_date - budget.start_date).to_i + 1,
        budgeted_spending: budget.budgeted_spending.to_s, actual_spending: budget.actual_spending.to_s,
        available_to_spend: budget.available_to_spend.to_s, total_rollover: budget.total_rolled_over.to_s,
        uncategorised_spend: budget.uncategorized_budget_category.actual_spending.to_s,
        categories: rows.map { |row| pace_row(row) } }
      raise ActiveRecord::Rollback
    end
    result
  rescue ArgumentError, TypeError
    invalid!("invalid_arguments", "Use an ISO 8601 date.")
  end

  def preview(params)
    budget = find_budget(resolve_month_start(params["month"]))
    changes = validate_changes(params["categories"])
    result = nil
    Budget.transaction(requires_new: true) do
      lock_budget!(budget)
      before = allocations(budget)
      apply_changes!(budget, changes)
      after = allocations(budget.reload)
      result = { success: true, before: before, after: after,
        preview_token: @token.issue({ budget_id: budget.id, before: before, changes: changes }) }
      raise ActiveRecord::Rollback
    end
    result
  rescue Assistant::Error, ActiveRecord::RecordInvalid => e
    invalid!("validation_failed", e.message)
  end

  def update(params)
    approved = @token.read(params["preview_token"])
    budget = family.budgets.find_by(id: approved["budget_id"], user_id: owner_id)
    invalid!("not_found", "Budget not found.") unless budget
    invalid!("currency_changed", "The budget currency differs from the family currency.") unless budget.currency == family.currency
    invalid!("not_authorized", "You cannot edit this budget.") unless budget.editable_by?(@user)

    result = Budget.transaction(requires_new: true) do
      lock_budget!(budget)
      before = allocations(budget)
      invalid!("conflict", "Budget allocations changed; preview again.") unless before.as_json == approved["before"]
      apply_changes!(budget, approved["changes"])
      after = allocations(budget.reload)
      { success: true, before: before, after: after,
        audit_id: Mcp::Audit.record!(user: @user, tool: "update_budget_allocation", before: before, after: after) }
    end
    Budget::RolloverCalculator.new(family: family, user: budget.user).recompute!
    result
  rescue ActiveRecord::RecordInvalid => e
    invalid!("validation_failed", e.message)
  end

  private
    attr_reader :family

    def owner_id
      family.personal_budgets? ? @user.id : nil
    end

    def find_budget(date)
      start_date, end_date = Budget.period_for(date, family: family)
      budget = family.budgets.find_by(start_date: start_date, end_date: end_date, user_id: owner_id)
      invalid!("not_found", "No existing budget for this period. Initialize it in Sure first.") unless budget
      invalid!("currency_changed", "The budget currency differs from the family currency.") unless budget.currency == family.currency
      budget
    end

    def lock_budget!(budget)
      budget.lock!
      invalid!("not_authorized", "You cannot edit this budget.") unless budget.editable_by?(@user)
      budget.budget_categories.reorder(:id).lock.load
      budget.reload
    end

    def allocations(budget)
      { budget_id: budget.id, currency: budget.currency, updated_at: budget.updated_at.utc.iso8601(6), budgeted_spending: budget.budgeted_spending.to_s,
        expected_income: budget.expected_income.to_s,
        categories: budget.budget_categories.sort_by(&:category_id).map do |row|
          { category_id: row.category_id, parent_id: row.category.parent_id, amount: row.budgeted_spending.to_s,
            updated_at: row.updated_at.utc.iso8601(6) }
        end }
    end

    def validate_changes(changes)
      unless changes.is_a?(Array) && changes.size.in?(1..100) && changes.all? { |row| row.is_a?(Hash) && row.keys.sort == %w[amount category_id] }
        invalid!("invalid_arguments", "Provide 1 to 100 category_id and amount objects.")
      end
      ids = changes.map { |row| row["category_id"] }
      unless ids.all? { |id| UuidFormat.valid?(id) } && ids.uniq.size == ids.size
        invalid!("invalid_arguments", "Category IDs must be valid and unique.")
      end
      changes.map do |row|
        amount = BigDecimal(row["amount"].to_s)
        invalid!("invalid_amount", "Amounts must be finite and non-negative.") unless amount.finite? && amount >= 0
        row.merge("amount" => amount.to_s)
      end
    rescue ArgumentError
      invalid!("invalid_amount", "Amounts must be finite and non-negative.")
    end

    def apply_changes!(budget, changes)
      rows = budget.budget_categories.index_by(&:category_id)
      planned = changes.map do |change|
        row = rows[change["category_id"]]
        invalid!("invalid_category", "The category has no allocation in this budget.") unless row
        [ row, BigDecimal(change["amount"].to_s) ]
      end
      planned.sort_by { |row, _| row.subcategory? ? 0 : 1 }.each do |row, amount|
        row.update_budgeted_spending!(amount)
      end
    end

    def pace_row(row)
      { category_id: row.category_id, name: row.name, parent_id: row.category.parent_id,
        allocated: row.budgeted_spending.to_s, displayed_allocation: row.display_budgeted_spending.to_s,
        actual: row.actual_spending.to_s, rollover: row.display_rolled_over_amount.to_s,
        remaining: row.available_to_spend.to_s, percent_spent: row.percent_of_budget_spent,
        inherits_parent_budget: row.inherits_parent_budget? }
    end

    def invalid!(code, message)
      raise Mcp::Reconciliation::Invalid.new(code, message)
    end
end
