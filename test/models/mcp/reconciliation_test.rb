require "test_helper"

class Mcp::ReconciliationTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @transaction = transactions(:one)
    @tools = Mcp::Tools.new(@user, %w[mcp:read transactions:categorise transactions:metadata])
  end

  test "lists uncategorised transactions with a timestamp filter and cursor" do
    since = Time.current.iso8601(6)
    travel 1.second
    @transaction.update!(category: nil)
    result = @tools.call("list_transactions", "uncategorised" => true, "page_size" => 1,
      "updated_since" => since)
    assert_equal [ @transaction.id ], result[:transactions].map { |row| row[:transaction_id] }
    row = result[:transactions].first
    assert_nil row[:category_id]
    assert_equal @transaction.entry.account_id, row[:account_id]
    assert row[:updated_at].present?

    next_page = @tools.call("list_transactions", "uncategorised" => true, "page_size" => 1,
      "updated_since" => since, "cursor" => result[:next_cursor])
    assert_not_includes next_page[:transactions].map { |item| item[:transaction_id] }, @transaction.id
  end

  test "category update is audited and rejects a stale version" do
    version = snapshot[:updated_at]
    category = categories(:subcategory)
    assert_difference -> { Mcp::Audit.count }, 1 do
      result = @tools.call("update_transaction_category", "transaction_id" => @transaction.id,
        "category_id" => category.id, "expected_updated_at" => version)
      assert result[:success], result.inspect
      assert_equal categories(:food_and_drink).id, result[:before][:category_id]
      assert_equal category.id, result[:after][:category_id]
      audit = Mcp::Audit.find(result[:audit_id])
      assert_equal @user, audit.user
      assert_equal @user.family, audit.family
      assert_equal category.id, audit.after_values["category_id"]
      assert_equal snapshot[:updated_at], result[:after][:updated_at]
    end
    assert @transaction.reload.locked?(:category_id)

    assert_no_difference -> { Mcp::Audit.count } do
      result = @tools.call("update_transaction_category", "transaction_id" => @transaction.id,
        "category_id" => nil, "expected_updated_at" => version)
      assert_equal "conflict", result[:error]
    end
    assert_equal category.id, @transaction.reload.category_id
  end

  test "entry-only changes invalidate a transaction version" do
    version = snapshot[:updated_at]
    @transaction.entry.update!(notes: "Human edit")
    result = @tools.call("update_transaction_metadata", "transaction_id" => @transaction.id,
      "notes" => "Agent edit", "expected_updated_at" => version)
    assert_equal "conflict", result[:error]
    assert_equal "Human edit", @transaction.reload.entry.notes
  end

  test "tag-only edits invalidate the version before a replacement is allowed" do
    version = snapshot[:updated_at]
    tag = tags(:three)
    assert_not_includes @transaction.tag_ids, tag.id
    @transaction.toggle_tag!(tag)
    expected_tags = @transaction.reload.tag_ids.sort
    assert_includes expected_tags, tag.id

    result = @tools.call("update_transaction_metadata", "transaction_id" => @transaction.id,
      "tags" => [], "expected_updated_at" => version)
    assert_equal "conflict", result[:error]
    assert_equal expected_tags, @transaction.reload.tag_ids.sort
  end

  test "merchant and metadata edits change only specified fields" do
    amount = @transaction.entry.amount
    result = @tools.call("update_transaction_merchant", "transaction_id" => @transaction.id,
      "merchant_id" => nil, "expected_updated_at" => snapshot[:updated_at])
    assert result[:success], result.inspect
    assert_nil result[:after][:merchant_id]

    result = @tools.call("update_transaction_metadata", "transaction_id" => @transaction.id,
      "name" => "Identified charge", "notes" => "Receipt found", "tags" => [ tags(:one).id ],
      "expected_updated_at" => result[:after][:updated_at])
    assert result[:success], result.inspect
    assert_equal [ tags(:one).id ], result[:after][:tags]
    assert_equal "Identified charge", result[:after][:name]
    assert_equal "Receipt found", result[:after][:notes]
    assert_equal amount, @transaction.reload.entry.amount
    assert @transaction.locked?(:tag_ids)
  end

  test "dry-run is default and a stale batch item aborts all writes" do
    other = transactions(:transfer_out)
    other_version = Mcp::Reconciliation.new(@user).snapshot(other)[:updated_at]
    updates = [
      { "transaction_id" => @transaction.id, "category_id" => nil, "expected_updated_at" => snapshot[:updated_at] },
      { "transaction_id" => other.id, "category_id" => categories(:subcategory).id, "expected_updated_at" => other_version }
    ]

    assert_no_difference -> { Mcp::Audit.count } do
      preview = @tools.call("bulk_update_transaction_categories", "updates" => updates)
      assert preview[:success], preview.inspect
      assert preview[:dry_run]
      assert_nil preview[:results].first[:after][:category_id]
      assert_nil preview[:results].first[:audit_id]
      assert_equal categories(:food_and_drink).id, @transaction.reload.category_id

      other.entry.update!(notes: "Changed after review")
      result = @tools.call("bulk_update_transaction_categories", "updates" => updates, "dry_run" => false)
      assert_not result[:success]
      assert_equal %w[batch_aborted conflict], result[:results].map { |row| row[:error] }
      assert_equal categories(:food_and_drink).id, @transaction.reload.category_id
    end

    updates.last["expected_updated_at"] = Mcp::Reconciliation.new(@user).snapshot(other.reload)[:updated_at]
    assert_difference -> { Mcp::Audit.count }, 2 do
      result = @tools.call("bulk_update_transaction_categories", "updates" => updates, "dry_run" => false)
      assert result[:success], result.inspect
      assert result[:results].all? { |item| item[:audit_id].present? }
    end
    assert_nil @transaction.reload.category_id
  end

  test "queues immediate rules only for changed rows in a committed batch" do
    unchanged = transactions(:transfer_out)
    same = Mcp::Reconciliation.new(@user).snapshot(unchanged)
    updates = [
      { "transaction_id" => @transaction.id, "category_id" => nil, "expected_updated_at" => snapshot[:updated_at] },
      { "transaction_id" => unchanged.id, "category_id" => same[:category_id], "expected_updated_at" => same[:updated_at] }
    ]

    Rule.expects(:apply_immediately_later).never
    assert @tools.call("bulk_update_transaction_categories", "updates" => updates)[:success]
    Rule.expects(:apply_immediately_later).once.with(@user.family, [ @transaction.id ])
    assert @tools.call("bulk_update_transaction_categories", "updates" => updates, "dry_run" => false)[:success]
  end

  test "does not queue rules or retain audits if an enclosing transaction rolls back" do
    Rule.expects(:apply_immediately_later).never
    original = snapshot

    assert_no_difference -> { Mcp::Audit.count } do
      Transaction.transaction(requires_new: true) do
        result = @tools.call("update_transaction_metadata", "transaction_id" => @transaction.id,
          "name" => "Renamed charge", "expected_updated_at" => original[:updated_at])
        assert result[:success], result.inspect
        raise ActiveRecord::Rollback
      end
    end

    assert_equal original[:name], @transaction.reload.entry.name
  end

  test "rejects categorizations on a matched inflow without blocking the outflow or notes" do
    outflow = create_transaction(date: Date.current, account: accounts(:depository), amount: 500, kind: "investment_contribution").transaction
    inflow = create_transaction(date: Date.current, account: accounts(:investment), amount: -500, kind: "funds_movement").transaction
    Transfer.create!(inflow_transaction: inflow, outflow_transaction: outflow)
    inflow.update!(kind: "standard")
    service = Mcp::Reconciliation.new(@user)
    category = categories(:subcategory)
    inflow_update = { "transaction_id" => inflow.id, "expected_updated_at" => service.snapshot(inflow.reload)[:updated_at] }
    outflow_update = { "transaction_id" => outflow.id, "category_id" => category.id,
      "expected_updated_at" => service.snapshot(outflow.reload)[:updated_at] }

    assert_no_difference -> { Mcp::Audit.count } do
      result = @tools.call("update_transaction_category", inflow_update.merge("category_id" => category.id))
      assert_equal "category_not_editable", result[:error]
      result = @tools.call("bulk_update_transaction_categories", "dry_run" => false,
        "updates" => [ outflow_update, inflow_update.merge("category_id" => nil) ])
      assert_not result[:success]
      assert_equal %w[batch_aborted category_not_editable], result[:results].map { |item| item[:error] }
    end
    assert_nil inflow.reload.category_id
    assert @tools.call("update_transaction_category", outflow_update)[:success]
    assert_equal category.id, outflow.reload.category_id
    assert @tools.call("update_transaction_metadata", inflow_update.merge("notes" => "Contribution receipt"))[:success]
    assert_equal "Contribution receipt", inflow.reload.entry.notes
  end

  test "does not accept a foreign category, amount changes or read-only account edits" do
    foreign = Category.create!(family: families(:empty), name: "Foreign", color: "#e99537", lucide_icon: "tag")
    result = @tools.call("update_transaction_category", "transaction_id" => @transaction.id,
      "category_id" => foreign.id, "expected_updated_at" => snapshot[:updated_at])
    assert_equal "invalid_reference", result[:error]

    result = @tools.call("update_transaction_metadata", "transaction_id" => @transaction.id,
      "amount" => 20, "expected_updated_at" => snapshot[:updated_at])
    assert_equal "invalid_arguments", result[:error]

    member = users(:family_member)
    shared = transactions(:transfer_in)
    result = Mcp::Tools.new(member, %w[mcp:read transactions:categorise]).call("update_transaction_category",
      "transaction_id" => shared.id, "category_id" => nil,
      "expected_updated_at" => Mcp::Reconciliation.new(member).snapshot(shared)[:updated_at])
    assert_equal "not_authorized", result[:error]
  end

  test "change feed includes category changes and deletion tombstones" do
    since = 1.second.ago.iso8601(6)
    @transaction.update!(category: nil)
    changes = @tools.call("list_transaction_changes", "since" => since)[:changes]
    row = changes.find { |item| item[:transaction_id] == @transaction.id }
    assert_equal "upsert", row[:change]
    assert_nil row[:category_id]

    @transaction.entry.destroy!
    changes = @tools.call("list_transaction_changes", "since" => since)[:changes]
    row = changes.find { |item| item[:transaction_id] == @transaction.id }
    assert_equal "deleted", row[:change]
  end

  test "uncategorised summary reports separate totals by account merchant and currency" do
    @transaction.update!(category: nil)
    result = @tools.call("list_uncategorised_summary", {})
    row = result[:groups].find { |item| item[:account_id] == @transaction.entry.account_id && item[:merchant_id] == @transaction.merchant_id }
    assert_equal 1, row[:count]
    assert_equal "USD", row[:currency]
    assert_equal @transaction.entry.amount, BigDecimal(row[:expenses])
  end

  private
    def snapshot
      Mcp::Reconciliation.new(@user).snapshot(@transaction.reload)
    end
end
