class Mcp::TransferMatch
  def initialize(user)
    @user = user
    @reconciliation = Mcp::Reconciliation.new(user)
    @token = Mcp::PreviewToken.new(user, "transfer-match")
  end

  def preview(params)
    Transfer.transaction(requires_new: true) do
      pair = find_pair(params["transaction_ids"], lock: true)
      transfer = validate_pair(pair)
      before = snapshots(pair)
      { success: true, before: before, outflow_kind: Transfer.kind_for_account(
        transfer.to_account, from_account: transfer.from_account),
        existing_pending_match: transfer.persisted?, preview_token: @token.issue(before) }
    end
  rescue Transfer::Matcher::Error => e
    invalid!(e.code.to_s, e.message)
  end

  def confirm(params)
    expected = @token.read(params["preview_token"])
    Transfer.transaction(requires_new: true) do
      pending_id = expected.first["transfer_id"]
      if pending_id
        # Both transaction IDs are in the signed preview; recheck their current
        # writable account scope before using a locked transfer.
        pending = Transfer.find_by(id: pending_id)
        invalid!("conflict", "The pending match changed; preview again.") unless pending
        pending.lock!
      end
      pair = find_pair(expected.map { |row| row.fetch("transaction_id") }, lock: true)
      before = snapshots(pair)
      invalid!("conflict", "The pair changed; preview again.") unless before.as_json == expected
      transfer = validate_pair(pair)
      if transfer.persisted?
        invalid!("conflict", "The pending match changed; preview again.") unless transfer.pending?
        transfer.confirm!
      else
        transfer = Transfer::Matcher.new(pair.first).match_with!(pair.last)
      end
      after = snapshots(pair.map(&:reload))
      { success: true, transfer_id: transfer.id, before: before, after: after,
        audit_id: Mcp::Audit.record!(user: @user, tool: "confirm_transfer_match", before: before, after: after) }
    end
  rescue Transfer::Matcher::Error => e
    invalid!(e.code.to_s, e.message)
  end

  private
    def find_pair(ids, lock: false)
      unless ids.is_a?(Array) && ids.size == 2 && ids.uniq.size == 2 && ids.all? { |id| UuidFormat.valid?(id) }
        invalid!("invalid_arguments", "Provide exactly two distinct transaction IDs.")
      end

      scope = @user.family.transactions.joins(:entry)
        .where(entries: { account_id: @user.family.accounts.visible.writable_by(@user).select(:id) })
        .where(id: ids).order("transactions.id")
      scope = scope.lock("FOR UPDATE OF transactions") if lock
      rows = scope.to_a
      invalid!("not_found", "Both transactions must be in writable accounts.") unless rows.size == 2
      if lock
        Entry.where(entryable_type: "Transaction", entryable_id: ids).order(:id).lock.load
        rows.each(&:reload)
        writable_ids = @user.family.accounts.visible.writable_by(@user).where(id: rows.map { |txn| txn.entry.account_id }).pluck(:id)
        invalid!("not_found", "Both transactions must be in writable accounts.") unless rows.all? { |txn| writable_ids.include?(txn.entry.account_id) }
      end
      rows
    end

    def validate_pair(pair)
      if pair.any? { |txn| txn.entry.excluded? || txn.entry.split_child? || txn.entry.split_parent? }
        invalid!("invalid_transfer", "Split and excluded transactions cannot be matched.")
      end

      first, second = pair
      if first.transfer || second.transfer
        transfer = first.transfer
        if transfer&.pending? && second.transfer&.id == transfer.id
          return transfer if transfer.valid?
        end
        invalid!("already_linked", "One or both transactions are already linked.")
      end
      Transfer::Matcher.new(first).match_with!(second, dry_run: true)
    end

    def snapshots(pair)
      pair.map do |txn|
        @reconciliation.snapshot(txn).merge(transfer_id: txn.transfer&.id, transfer_status: txn.transfer&.status)
      end
    end

    def invalid!(code, message)
      raise Mcp::Reconciliation::Invalid.new(code, message)
    end
end
