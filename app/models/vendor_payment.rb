class VendorPayment < ApplicationRecord
  include DashboardCacheBust
  belongs_to :vendor
  belongs_to :vendor_purchase

  validates :amount_paid, presence: true, numericality: { greater_than: 0 }
  validates :payment_date, presence: true
  validates :payment_mode, inclusion: { in: %w[Cash Cheque UPI NEFT RTGS Card Bank] }

  after_create -> { adjust_purchase_paid_amount(amount_paid) }
  after_destroy -> { adjust_purchase_paid_amount(-amount_paid) }
  # Payment-made journal: Dr Accounts Payable / Cr Cash or Bank (see AutoJournal).
  after_commit -> { AutoJournal.sync_vendor_payment(self) }, on: [:create, :update]
  after_commit -> { AutoJournal.remove_for('VendorPayment', id) }, on: :destroy

  def payment_number
    "PAY#{id.to_s.rjust(6, '0')}"
  end

  def payment_mode_badge_class
    case payment_mode
    when 'Cash'
      'badge-success'
    when 'Cheque'
      'badge-warning'
    when 'UPI', 'NEFT', 'RTGS', 'Bank'
      'badge-info'
    when 'Card'
      'badge-primary'
    else
      'badge-secondary'
    end
  end

  private

  # Adds to / takes from the purchase's paid_amount instead of re-summing the
  # payment rows: "mark as paid" and the purchase form set paid_amount directly
  # without a VendorPayment, and a re-sum would wipe that out.
  def adjust_purchase_paid_amount(change)
    return if vendor_purchase.nil? || vendor_purchase.destroyed?

    current = VendorPurchase.where(id: vendor_purchase_id).lock.pick(:paid_amount).to_d # not the possibly stale loaded value
    vendor_purchase.update_column(:paid_amount, [current + change, 0].max)
  end
end