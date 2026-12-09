class Mcp::Reconciliation
  MAX_PAGE_SIZE = 100
  MAX_BATCH_SIZE = 100
  VERSION_SQL = "GREATEST(entries.updated_at, transactions.updated_at)".freeze

  class Invalid < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  def initialize(user)
    @user = user
    @family = user.family
  end

  def list(params)
    consistent_read { list_page(params) }
  end

  private def list_page(params)
    scope = filtered_scope(params)
    size = page_size(params)
    page = page_number(params)
    rows = after_cursor(scope, params["cursor"]).order(Arel.sql("#{VERSION_SQL} ASC"), "transactions.id ASC")
      .offset(params["cursor"].present? ? 0 : (page - 1) * size).limit(size + 1)
      .includes(:tags, entry: :account).to_a
    results = rows.first(size).map { |txn| snapshot(txn) }

    { transactions: results, page: page, page_size: size, has_more: rows.length > size,
      next_cursor: cursor_for(results.last) }
  end

  # This is a coalesced synchronization feed, not an event-by-event history.
  # Live rows report their latest state; normal ledger deletions leave a durable
  # tombstone. Both use the same ordering and inclusive timestamp boundary.
  def changes(params)
    consistent_read { changes_page(params) }
  end

  private def changes_page(params)
    since = parse_timestamp(params["since"])
    size = page_size(params)
    rows = after_cursor(filtered_scope("updated_since" => params["since"]), params["cursor"])
      .order(Arel.sql("#{VERSION_SQL} ASC"), "transactions.id ASC").limit(size + 1)
      .includes(:tags, entry: :account).map { |txn| snapshot(txn).merge(change: "upsert") }

    deletions = Mcp::TransactionDeletion.where(family_id: @family.id,
      account_id: @user.accessible_accounts.visible.select(:id)).where("created_at >= ?", since)
    if params["cursor"].present?
      time, id = parse_cursor(params["cursor"])
      deletions = deletions.where("(created_at, transaction_id) > (?, ?)", time, id)
    end
    rows += deletions.order(:created_at, :transaction_id).limit(size + 1).map do |deleted|
      { transaction_id: deleted.transaction_id, account_id: deleted.account_id,
        updated_at: deleted.created_at.utc.iso8601(6), change: "deleted" }
    end
    rows.sort_by! { |row| [ row[:updated_at], row[:transaction_id] ] }
    results = rows.first(size)
    { changes: results, has_more: rows.length > size, next_cursor: cursor_for(results.last) }
  end

  def summary(params)
    consistent_read { summary_page(params) }
  end

  private def summary_page(params)
    scope = filtered_scope(params.merge("uncategorised" => true))
    groups = scope.group("entries.account_id", "transactions.merchant_id", "entries.currency")
    counts = groups.count
    expense_kinds = %w[loan_payment investment_contribution]
    income = groups.where.not(kind: expense_kinds).where("entries.amount < 0").sum("entries.amount")
    expenses = groups.where("entries.amount >= 0 OR transactions.kind IN (?)", expense_kinds).sum(Arel.sql("ABS(entries.amount)"))
    accounts = @user.accessible_accounts.where(id: counts.keys.map(&:first)).index_by(&:id)
    merchants = @family.available_merchants_for(@user).where(id: counts.keys.map { |key| key[1] }.compact).index_by(&:id)
    rows = counts.map do |key, count|
      account_id, merchant_id, currency = key
      { account_id: account_id, account: accounts[account_id]&.name, merchant_id: merchant_id,
        merchant: merchants[merchant_id]&.name, currency: currency, count: count,
        income: (-income.fetch(key, 0)).to_d.to_s("F"), expenses: expenses.fetch(key, 0).to_d.to_s("F") }
    end
    rows.sort_by! { |row| [ -row[:count], row[:account_id], row[:merchant_id].to_s, row[:currency] ] }
    size = page_size(params)
    page = page_number(params)
    { groups: rows.slice((page - 1) * size, size) || [], page: page, page_size: size, total_groups: rows.size }
  end

  def update(tool, params, fields:)
    result = bulk(tool, [ params ], fields: fields, dry_run: false)
    result[:results].first.merge(success: result[:success])
  end

  # All records are locked and validated before any writes. Invalid items
  # abort the entire batch, including its audit rows.
  def bulk(tool, updates, fields:, dry_run:)
    unless updates.is_a?(Array) && updates.size.in?(1..MAX_BATCH_SIZE) && updates.all? { |row| row.is_a?(Hash) }
      raise Invalid.new("invalid_arguments", "Provide 1 to #{MAX_BATCH_SIZE} update objects.")
    end
    ids = updates.map { |row| row["transaction_id"] }
    unless ids.all? { |id| UuidFormat.valid?(id) } && ids.uniq.size == ids.size
      raise Invalid.new("invalid_arguments", "Transaction IDs must be valid and unique.")
    end

    results = []
    changed_ids = []
    success = false
    Transaction.transaction(requires_new: true) do
      txns = scope.where(id: ids).order("transactions.id").lock("FOR UPDATE OF transactions").index_by(&:id)
      Entry.where(entryable_type: "Transaction", entryable_id: txns.keys).order(:id).lock.load

      plans = updates.map do |params|
        txn = txns[params["transaction_id"]]
        begin
          prepare(txn, params, fields)
        rescue Invalid => e
          { error: e.code, message: e.message }
        end
      end

      if plans.any? { |plan| plan[:error] }
        results = plans.zip(ids).map do |plan, id|
          { transaction_id: id }.merge(plan[:error] ? plan : { error: "batch_aborted", message: "Another item failed validation." })
        end
        raise ActiveRecord::Rollback
      end

      plans.each do |plan|
        txn = plan.fetch(:transaction)
        before = plan.fetch(:before)
        if dry_run
          results << { transaction_id: txn.id, before: before, after: before.merge(plan.fetch(:changes)), audit_id: nil }
        else
          apply!(txn, plan.fetch(:changes))
          after = snapshot(txn.reload)
          changed_ids << txn.id if plan.fetch(:rule_input) != txn.entry.rule_input_snapshot(tag_ids: after[:tags])
          audit_id = Mcp::Audit.record!(user: @user, tool: tool, before: before, after: after)
          results << { transaction_id: txn.id, before: before, after: after, audit_id: audit_id }
        end
      end
      if changed_ids.any?
        ActiveRecord.after_all_transactions_commit { Rule.apply_immediately_later(@family, changed_ids) }
      end
      success = true
    end
    { success: success, dry_run: dry_run, atomic: true, results: results }
  rescue ActiveRecord::RecordInvalid
    { success: false, dry_run: dry_run, atomic: true,
      results: ids.map { |id| { transaction_id: id, error: "validation_failed", message: "No updates were committed." } } }
  end

  def snapshot(txn)
    entry = txn.entry
    { transaction_id: txn.id, account_id: entry.account_id, account: entry.account.name,
      name: entry.name, notes: entry.notes, date: entry.date.iso8601,
      amount: entry.amount.to_s("F"), currency: entry.currency, kind: txn.kind,
      category_id: txn.category_id, merchant_id: txn.merchant_id, tags: txn.tag_ids.sort,
      updated_at: [ entry.updated_at, txn.updated_at ].max.utc.iso8601(6) }
  end

  private
    # A page's row ordering, metadata and versions must describe the same
    # database snapshot, including tags and entry fields loaded separately.
    def consistent_read(&block)
      return yield if Transaction.connection.transaction_open?

      Transaction.transaction(isolation: :repeatable_read, &block)
    end

    def scope
      @family.transactions.joins(:entry)
        .where(entries: { account_id: @user.accessible_accounts.visible.select(:id) })
    end

    def filtered_scope(params)
      rows = scope
      if params["uncategorised"] == true
        rows = rows.where(category_id: nil).where.not(kind: Transaction::UNCATEGORIZED_EXCLUDED_KINDS)
          .where(entries: { excluded: false })
      end
      if params["updated_since"].present?
        since = parse_timestamp(params["updated_since"])
        rows = rows.where("entries.updated_at >= :since OR transactions.updated_at >= :since", since: since)
      end
      %w[start_date end_date].each do |key|
        next unless params[key].present?
        date = Date.iso8601(params[key])
        rows = key == "start_date" ? rows.where("entries.date >= ?", date) : rows.where("entries.date <= ?", date)
      end
      rows
    rescue ArgumentError, TypeError
      raise Invalid.new("invalid_arguments", "Invalid date filter.")
    end

    def cursor_for(row)
      return nil unless row
      "#{row[:updated_at]}|#{row[:transaction_id]}"
    end

    def parse_cursor(cursor)
      timestamp, id = cursor.to_s.split("|", 2)
      raise Invalid.new("invalid_cursor", "Invalid pagination cursor.") unless UuidFormat.valid?(id)
      [ parse_timestamp(timestamp), id ]
    end

    def after_cursor(relation, cursor)
      return relation if cursor.blank?
      time, id = parse_cursor(cursor)
      relation.where("(#{VERSION_SQL}, transactions.id) > (?, ?)", time, id)
    end

    def parse_timestamp(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      raise Invalid.new("invalid_timestamp", "Use an ISO 8601 timestamp with timezone.")
    end

    def page_size(params)
      (params["page_size"] || 50).to_i.clamp(1, MAX_PAGE_SIZE)
    end

    def page_number(params)
      [ params["page"].to_i, 1 ].max
    end

    def prepare(txn, params, fields)
      raise Invalid.new("not_found", "Transaction not found.") unless txn
      txn.reload
      entry = txn.entry
      changes = params.slice(*fields)
      unless changes.any? && (params.keys - fields - %w[transaction_id expected_updated_at]).empty?
        raise Invalid.new("invalid_arguments", "Provide only the supported fields.")
      end

      permission = entry.account.permission_for(@user)
      allowed = permission.in?([ :owner, :full_control ]) || (permission == :read_write && !changes.key?("name"))
      raise Invalid.new("not_authorized", "You cannot edit these fields.") unless allowed
      raise Invalid.new("split_child", "Use the split editor for split children.") if entry.split_child?

      before = snapshot(txn)
      unless parse_timestamp(params["expected_updated_at"]) == parse_timestamp(before[:updated_at])
        raise Invalid.new("conflict", "Transaction changed; refresh it before retrying.")
      end
      if changes.key?("category_id") && txn.category_set_on_transfer_outflow?
        raise Invalid.new("category_not_editable", "Set the category on the transfer's outflow transaction.")
      end
      rule_input = entry.rule_input_snapshot(tag_ids: before[:tags])
      validate_changes!(changes, entry)
      txn.assign_attributes(changes.slice("category_id", "merchant_id"))
      raise Invalid.new("validation_failed", "Transaction is invalid.") unless txn.valid?

      { transaction: txn, before: before, changes: changes.symbolize_keys, rule_input: rule_input }
    end

    def validate_changes!(changes, entry)
      %w[category_id merchant_id].each do |key|
        next unless changes.key?(key) && !changes[key].nil?
        relation = key == "category_id" ? @family.categories : @family.available_merchants_for(@user)
        unless UuidFormat.valid?(changes[key]) && relation.exists?(id: changes[key])
          raise Invalid.new("invalid_reference", "#{key} is not available to this family.")
        end
      end
      if changes.key?("tags")
        tags = changes["tags"]
        unless tags.is_a?(Array) && tags.all? { |id| UuidFormat.valid?(id) } && @family.tags.where(id: tags).count == tags.uniq.size
          raise Invalid.new("invalid_tags", "Tags must be a list of family tag IDs.")
        end
        changes["tags"] = tags.uniq.sort
      end
      if changes.key?("name")
        unless changes["name"].is_a?(String) && changes["name"].strip.present?
          raise Invalid.new("invalid_name", "Name must not be blank.")
        end
        changes["name"] = changes["name"].strip
      end
      if changes.key?("notes") && !changes["notes"].nil? && !changes["notes"].is_a?(String)
        raise Invalid.new("invalid_notes", "Notes must be text or null.")
      end
      entry.assign_attributes(changes.slice("name", "notes"))
      unless entry.valid?
        raise Invalid.new("validation_failed", "Entry is invalid.")
      end
    end

    def apply!(txn, changes)
      entry = txn.entry
      transaction_attrs = changes.slice(:category_id, :merchant_id)
      txn.assign_attributes(transaction_attrs)
      txn.tag_ids = changes[:tags] if changes.key?(:tags)
      lock_fields = transaction_attrs.keys + (changes.key?(:tags) ? [ :tag_ids ] : [])
      txn.locked_attributes = txn.locked_attributes.merge(lock_fields.index_with { Time.current }.stringify_keys)
      txn.save!
      txn.record_category_usage!

      entry_attrs = changes.slice(:name, :notes)
      entry.assign_attributes(entry_attrs)
      entry.locked_attributes = entry.locked_attributes.merge(entry_attrs.keys.index_with { Time.current }.stringify_keys)
      entry.user_modified = true
      entry.save!
      entry.touch
    end
end
