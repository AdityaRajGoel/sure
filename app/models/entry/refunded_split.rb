# Splitting a purchase that has confirmed refunds. The split dialog says which
# part each refund moves to, or that it is unlinked; a part must stay at least
# as large as the refunds it takes (Refund#refund_fits_purchase). Other split
# paths (rules, the API, the assistant) still refuse a refunded purchase,
# since nobody is there to say where its refunds go. A linked refund itself is
# never split. See docs/llm-guides/refunds.md.
module Entry::RefundedSplit
  extend ActiveSupport::Concern

  # Splits a refunded purchase. `refund_parts` maps each confirmed refund's
  # transaction id to the index of the part it moves to, or "unlink". Returns
  # false when the entry stopped being splittable; raises RecordInvalid when a
  # refund has no part or doesn't fit its part, and nothing is saved.
  def split_refunded_once!(splits, refund_parts:)
    self.class.transaction do
      lock_split_refund_legs!
      with_split_lock do |txn|
        next false if txn.nil? || split_parent? || excluded? || txn.transfer? || txn.pending? || txn.refund_as_inflow.present?

        split_moving_refunds!(txn, splits, refund_parts)
        true
      end
    end
  end

  # Edits a split whose parts may carry refunds: the refunds go back to the
  # parent, then to the parts `refund_parts` names. Returns false when the
  # entry is no longer a split parent.
  def resplit_refunded!(splits, refund_parts:)
    self.class.transaction do
      lock_split_refund_legs!
      with_split_lock do |txn|
        next false unless split_parent?

        unsplit!(keep_refunds: true)
        split_moving_refunds!(txn, splits, refund_parts)
        true
      end
    end
  end

  # Whether the user can see every refund of this purchase or of its parts,
  # so the dialog can say where each one goes.
  def split_refunds_visible?
    ids = [ entryable_id, *child_entries.where(entryable_type: "Transaction").pluck(:entryable_id) ]
    refund_ids = Refund.where(outflow_transaction_id: ids).select(:inflow_transaction_id)
    Refund.accounts_visible?(Entry.where(entryable_type: "Transaction", entryable_id: refund_ids).pluck(:account_id))
  end

  # The part each refund of this split purchase is on, as an index into
  # `children` (the parts in the order the dialog lists them).
  def refund_part_indexes(children)
    part_index = children.each_with_index.to_h { |child, index| [ child.entryable_id, index ] }
    Refund.confirmed.where(outflow_transaction_id: part_index.keys)
      .pluck(:inflow_transaction_id, :outflow_transaction_id)
      .to_h { |refund_id, part_id| [ refund_id, part_index[part_id] ] }
  end

  # Splits `amount` (with this entry's sign) off this unlinked refund as a part
  # of its own and returns `[part, rest]`, or nil when it can't be split. The
  # other part keeps the rest. Both keep the name, category, merchant, tags and notes.
  # A split part gets a sibling under the same parent instead of being split
  # again, so splits never nest.
  def split_off_refund_part(amount)
    return unless transaction? && amount.abs < self.amount.abs && (amount <=> 0) == (self.amount <=> 0)

    copy = { name: name, notes: notes, category_id: entryable.category_id, merchant_id: entryable.merchant_id, tag_ids: entryable.tag_ids }
    if split_child?
      split_off_sibling(amount, copy)
    elsif split_once!([ copy.merge(amount: amount), copy.merge(amount: self.amount - amount) ])
      parts = child_entries.to_a
      part = parts.find { |child| child.amount == amount }
      [ part, (parts - [ part ]).first ]
    end
  end

  private
    # Gives this split part `amount` and a new sibling the rest, under the
    # parent's split lock (transaction row, then entry, as with_split_lock).
    # Returns `[self, sibling]`.
    def split_off_sibling(amount, copy)
      parent = parent_entry
      self.class.transaction do
        parent.entryable.lock!
        parent.lock!
        lock!
        return if entryable.refund_linked?

        rest = self.amount - amount
        update!(amount: amount)
        sibling = parent.child_entries.create!(
          account: account, date: date, name: copy[:name], amount: rest, currency: currency, notes: copy[:notes],
          import: import, import_locked: import_locked, excluded: excluded,
          entryable: Transaction.new(copy.slice(:category_id, :merchant_id, :tag_ids).merge(kind: entryable.kind))
        )
        [ self, sibling ]
      end
    end

    # Locks the purchase, its parts and their refunds in one id-ordered pass,
    # before the split lock takes the purchase again, so a split takes rows in
    # the order every other refund path does (Refund.lock_legs).
    def lock_split_refund_legs!
      ids = [ entryable_id, *child_entries.where(entryable_type: "Transaction").pluck(:entryable_id) ]
      Refund.lock_legs(*ids, *Refund.where(outflow_transaction_id: ids).pluck(:inflow_transaction_id))
    end

    def split_moving_refunds!(txn, splits, refund_parts)
      links = Refund.confirmed.where(outflow_transaction_id: txn.id).order(:id).to_a
      refund_parts = (refund_parts || {}).to_h.transform_keys(&:to_s)

      # A part must be a purchase to carry refunds, and unsplitting later
      # relies on every part being positive (Entry#unsplit!).
      if links.any? && splits.any? { |split| split[:amount].to_d <= 0 }
        errors.add(:base, :refund_part_not_positive)
        raise ActiveRecord::RecordInvalid, self
      end

      links.each do |link|
        choice = refund_parts[link.inflow_transaction_id.to_s].to_s
        next if choice == "unlink" || (choice.match?(/\A\d+\z/) && choice.to_i < splits.size)

        errors.add(:base, :refund_part_missing)
        raise ActiveRecord::RecordInvalid, self
      end

      # A pending suggestion on the purchase is for a transaction that no longer exists as such.
      Refund.pending.where(outflow_transaction_id: txn.id).destroy_all
      children = split!(splits)

      links.each do |link|
        choice = refund_parts[link.inflow_transaction_id.to_s].to_s
        next link.destroy! if choice == "unlink"

        link.moving_to_part = true
        link.update!(outflow_transaction: children[choice.to_i].entryable)
        link.copy_purchase_category
      end
    end
end
