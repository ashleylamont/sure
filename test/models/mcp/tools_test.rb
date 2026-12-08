require "test_helper"

class Mcp::ToolsTest < ActiveSupport::TestCase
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
