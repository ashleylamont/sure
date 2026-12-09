require "test_helper"

class Mcp::BudgetAllocationTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @budget = budgets(:one)
    @budget.sync_budget_categories
    @category = categories(:food_and_drink)
    @row = @budget.budget_categories.find_by!(category: @category)
    @tools = Mcp::Tools.new(@user, %w[mcp:read budgets:write])
  end

  test "preview is non-persistent, approval commits and audits exact changes" do
    initial = @row.budgeted_spending
    preview = @tools.call("preview_budget_allocation_changes", "categories" => [
      { "category_id" => @category.id, "amount" => 123 }
    ])
    assert preview[:success], preview.inspect
    assert_equal initial, @row.reload.budgeted_spending

    assert_difference -> { Mcp::Audit.count }, 1 do
      result = @tools.call("update_budget_allocation", "preview_token" => preview[:preview_token])
      assert result[:success], result.inspect
      assert Mcp::Audit.exists?(result[:audit_id])
    end
    assert_equal 123, @row.reload.budgeted_spending

    result = @tools.call("update_budget_allocation", "preview_token" => preview[:preview_token])
    assert_equal "conflict", result[:error]
  end

  test "changed allocation invalidates an approval" do
    preview = @tools.call("preview_budget_allocation_changes", "categories" => [
      { "category_id" => @category.id, "amount" => 123 }
    ])
    @row.update_budgeted_spending!(321)
    result = @tools.call("update_budget_allocation", "preview_token" => preview[:preview_token])
    assert_equal "conflict", result[:error]
    assert_equal 321, @row.reload.budgeted_spending
  end

  test "pace excludes spending dated after its requested cutoff" do
    before = @tools.call("get_budget_pace", "as_of" => @budget.start_date.iso8601)
    create_transaction(category: @category, amount: 150, date: @budget.start_date + 1.day)
    cutoff = @tools.call("get_budget_pace", "as_of" => @budget.start_date.iso8601)
    later = @tools.call("get_budget_pace", "as_of" => (@budget.start_date + 1.day).iso8601)
    assert_equal before[:actual_spending], cutoff[:actual_spending]
    assert_operator BigDecimal(later[:actual_spending]), :>=, BigDecimal(cutoff[:actual_spending]) + 150
  end

  test "pace uses the budget period and reports numeric actuals and carry" do
    result = @tools.call("get_budget_pace", "as_of" => @budget.start_date.iso8601)
    assert result[:success], result.inspect
    assert_equal 1, result[:elapsed_days]
    assert_equal @budget.start_date, result[:period][:start_date]
    assert result.key?(:uncategorised_spend)
    assert result[:categories].any? { |row| row[:category_id] == @category.id && row.key?(:rollover) }
  end
end
