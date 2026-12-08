require "test_helper"

class Mcp::TransferMatchTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @tools = Mcp::Tools.new(@user, %w[mcp:read transfers:write])
    @transfer = transfers(:one)
    @transfer.update!(status: "pending")
    @ids = [ @transfer.inflow_transaction_id, @transfer.outflow_transaction_id ]
  end

  test "preview and confirm an existing pending match without creating transactions" do
    preview = @tools.call("preview_transfer_match", "transaction_ids" => @ids)
    assert preview[:success], preview.inspect
    assert @transfer.reload.pending?
    assert_no_difference -> { Transaction.count } do
      assert_difference -> { Mcp::Audit.count }, 1 do
        result = @tools.call("confirm_transfer_match", "preview_token" => preview[:preview_token])
        assert result[:success], result.inspect
        assert_equal @transfer.id, result[:transfer_id]
        assert Mcp::Audit.exists?(result[:audit_id])
      end
    end
    assert @transfer.reload.confirmed?
  end

  test "confirmation rejects changed transactions" do
    preview = @tools.call("preview_transfer_match", "transaction_ids" => @ids)
    @transfer.outflow_transaction.entry.update!(notes: "Changed")
    result = @tools.call("confirm_transfer_match", "preview_token" => preview[:preview_token])
    assert_equal "conflict", result[:error]
    assert @transfer.reload.pending?
  end
end
