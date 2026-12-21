require "test_helper"

class Entry::RefundedSplitTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @clothing = @family.categories.create!(name: "Split clothing")
    @shoes = @family.categories.create!(name: "Split shoes")
    @purchase = create_transaction(account: accounts(:credit_card), name: "Zalando", amount: 200, date: 10.days.ago.to_date, category: @clothing)
    @refund = create_transaction(account: accounts(:depository), name: "Zalando refund", amount: -80, date: 2.days.ago.to_date)
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
  end

  test "a refunded purchase splits by hand, its refund moving to the part chosen" do
    assert_not @purchase.transaction.splittable?
    assert @purchase.transaction.splittable_by_hand?

    assert @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })

    shoes = @purchase.child_entries.find_by!(name: "Shoes")
    assert_equal shoes.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
    assert_equal @shoes.id, @refund.transaction.category_id
    assert @purchase.reload.excluded?
  end

  test "a refund can be unlinked while splitting" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => "unlink" })

    assert_nil @refund.transaction.reload.refund_as_inflow
    assert @purchase.reload.split_parent?
  end

  test "every refund needs a part, and a part must fit its refunds" do
    assert_raises(ActiveRecord::RecordInvalid) { @purchase.split_refunded_once!(two_parts, refund_parts: {}) }
    assert_not @purchase.reload.split_parent?

    error = assert_raises(ActiveRecord::RecordInvalid) do
      @purchase.split_refunded_once!(two_parts(shoes: 50), refund_parts: { @refund.entryable_id => 1 })
    end
    assert_match "Only $50.00 of this purchase is left to refund", error.message
    assert_not @purchase.reload.split_parent?
    assert_equal @purchase.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "other split paths still refuse a refunded purchase, and a linked refund is never split" do
    assert_not @purchase.split_once!(two_parts)
    assert_not @refund.transaction.splittable_by_hand?
    assert_not @refund.split_refunded_once!([ { name: "A", amount: -40 }, { name: "B", amount: -40 } ], refund_parts: {})
  end

  test "unsplitting moves the parts' refunds back to the purchase" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })

    assert_raises(Entry::SplitPartRefundLinkedError) { @purchase.reload.unsplit_once! }
    assert @purchase.reload.unsplit_once!(keep_refunds: true)

    assert_equal @purchase.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
    assert_equal @clothing.id, @refund.transaction.category_id
    assert_not @purchase.reload.excluded?
  end

  test "editing a split moves the refunds to the new parts" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    children = @purchase.reload.child_entries.in_split_order.to_a
    assert_equal({ @refund.entryable_id => 1 }, @purchase.refund_part_indexes(children))

    assert @purchase.resplit_refunded!(two_parts(shoes: 90), refund_parts: { @refund.entryable_id => 0 })

    clothes = @purchase.reload.child_entries.find_by!(name: "Clothes")
    assert_equal clothes.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "a split part with a linked refund on it still refuses to unsplit" do
    income = create_transaction(account: accounts(:depository), name: "Deposit", amount: -100, date: 1.day.ago.to_date)
    income.split!([ { name: "Part A", amount: -60 }, { name: "Part B", amount: -40 } ])
    part = income.child_entries.find_by!(name: "Part A")
    other = create_transaction(account: accounts(:credit_card), name: "Other purchase", amount: 100, date: 5.days.ago.to_date)
    Refund.link!(refund: part.transaction, purchase: other.transaction)

    assert_raises(Entry::SplitPartRefundLinkedError) { income.unsplit_once!(keep_refunds: true) }
  end

  test "a refund that is excluded since it was linked still moves to a part" do
    @refund.update_columns(excluded: true)

    assert @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    assert_equal @purchase.child_entries.find_by!(name: "Shoes").entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "a refunded purchase can't be split into a part that isn't spending" do
    error = assert_raises(ActiveRecord::RecordInvalid) do
      @purchase.split_refunded_once!([ { name: "A", amount: 250 }, { name: "B", amount: -50 } ], refund_parts: { @refund.entryable_id => 0 })
    end
    assert_match "must be an amount spent", error.message
  end

  test "split_refunds_visible? needs every refund in a visible account" do
    member = users(:family_member)
    Current.stubs(:user).returns(member)
    member.stubs(:accessible_accounts).returns(Account.where(id: accounts(:credit_card).id))

    assert_not @purchase.split_refunds_visible?
    assert_not @purchase.transaction.splittable_by_hand?
  end

  private
    def two_parts(shoes: 120)
      [
        { name: "Clothes", amount: 200 - shoes, category_id: @clothing.id },
        { name: "Shoes", amount: shoes, category_id: @shoes.id }
      ]
    end
end
