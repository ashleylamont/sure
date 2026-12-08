require "test_helper"

class Mcp::ToolsTest < ActiveSupport::TestCase
  test "granular writes require explicit read consent for the full workflow" do
    user = users(:family_admin)
    write_tools = {
      "transactions:categorise" => %w[bulk_update_transaction_categories update_transaction_category],
      "transactions:metadata" => %w[update_transaction_merchant update_transaction_metadata],
      "transfers:write" => %w[confirm_transfer_match],
      "rules:write" => %w[create_rule],
      "budgets:write" => %w[update_budget_allocation]
    }

    write_tools.each do |scope, names|
      tools = Mcp::Tools.new(user, [ scope ])
      assert_empty tools.definitions
      combined = Mcp::Tools.new(user, [ scope, "mcp:read" ])
      names.each { |name| assert combined.callable?(name) }
      (names + %w[get_transactions list_transactions]).each do |read_tool|
        refute tools.callable?(read_tool)
        assert_equal({ success: false, error: "not_authorized", message: "Tool is not available." },
          tools.call(read_tool, {}))
      end
    end
  end

  test "explicit read and legacy full grants retain read access" do
    user = users(:family_admin)
    read_only = Mcp::Tools.new(user, %w[mcp:read])
    combined = Mcp::Tools.new(user, %w[mcp:read rules:write])
    full = Mcp::Tools.new(user, %w[read_write])

    %w[get_transactions list_transactions].each do |tool|
      assert read_only.callable?(tool)
      assert combined.callable?(tool)
      assert full.callable?(tool)
    end
    refute read_only.callable?("create_rule")
    assert combined.callable?("create_rule")
    assert full.callable?("update_budget_allocation")
  end

  test "scoped rule creation is audited and cannot create active or non-category rules" do
    user = users(:family_admin)
    tools = Mcp::Tools.new(user, %w[mcp:read rules:write])
    params = {
      "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "Starbucks" } ],
      "actions" => [ { "action_type" => "set_transaction_category", "value" => categories(:food_and_drink).id } ]
    }

    assert_no_difference -> { Mcp::Audit.count } do
      preview = tools.call("preview_rule", params)
      assert preview[:success], preview.inspect
    end
    assert_difference -> { Mcp::Audit.count }, 1 do
      result = tools.call("create_rule", params)
      assert result[:success], result.inspect
      assert_not user.family.rules.find(result[:rule][:id]).active?
      assert Mcp::Audit.exists?(result[:audit_id])
    end

    assert_not tools.callable?("apply_rule")
    assert_no_difference -> { Rule.count } do
      result = tools.call("create_rule", params.merge("actions" => [ { "action_type" => "exclude_transaction" } ]))
      assert_equal "invalid_rule", result[:error]
    end
  end
end
