class Invoice < ApplicationRecord
  belongs_to :customer, optional: true
  belongs_to :created_by_user, class_name: 'User', foreign_key: 'created_by', optional: true
  has_many :invoice_items, dependent: :destroy

  accepts_nested_attributes_for :invoice_items, allow_destroy: true, reject_if: :all_blank

  enum :status, { draft: 'draft', sent: 'sent', paid: 'paid', overdue: 'overdue', cancelled: 'cancelled' }
  enum :payment_status, { unpaid: 0, partially_paid: 1, fully_paid: 2 }

  validates :invoice_number, presence: true, uniqueness: true
  validates :total_amount, presence: true, numericality: { greater_than: 0 }
  validates :invoice_date, presence: true
  validates :discount_amount, numericality: { greater_than_or_equal_to: 0 }

  before_validation :generate_invoice_number, on: :create
  before_validation :calculate_total_from_items
  before_create :generate_share_token
  after_update :sync_booking_payment_status, if: :saved_change_to_payment_status?
  after_update :sync_booking_delivery_charge, if: :saved_change_to_delivery_charge?
  after_save :sync_booking_items_from_invoice
  # Sales + payment-received journals (see AutoJournal).
  after_commit -> { AutoJournal.sync_invoice(self) }, on: [:create, :update]
  after_commit -> { AutoJournal.remove_for('Invoice', id) }, on: :destroy

  scope :for_month, ->(month, year) { where(invoice_date: Date.new(year, month).beginning_of_month..Date.new(year, month).end_of_month) }

  # Keeps the originating Booking's payment_status/label in sync when an invoice is
  # marked paid (or unpaid) from the invoices screen, mirroring Booking#sync_invoice_payment_status.
  def sync_booking_payment_status
    return if invoice_number.blank?

    booking = Booking.find_by(invoice_number: invoice_number)
    return unless booking

    target_status = case payment_status
                     when 'fully_paid' then 'paid'
                     when 'partially_paid' then 'partially_paid'
                     else 'unpaid'
                     end

    booking.update(payment_status: target_status) unless booking.payment_status == target_status
  end

  # Keeps the originating Booking's shipping_charges in sync when the delivery charge is
  # edited from the invoice screen, mirroring Booking#sync_invoice_delivery_charge.
  def sync_booking_delivery_charge
    return if invoice_number.blank?

    booking = Booking.find_by(invoice_number: invoice_number)
    return unless booking
    return if booking.shipping_charges.to_f == delivery_charge.to_f

    booking.update(shipping_charges: delivery_charge)
  end

  # Walk-in invoices have no `customer` association — the Booking they were
  # generated from carries the display name/address/phone instead. Memoized
  # since customer_display_name/address/mobile are all called per invoice view.
  def related_booking
    return @related_booking if defined?(@related_booking)
    @related_booking = invoice_number.present? ? Booking.find_by(invoice_number: invoice_number) : nil
  end

  # Get customer display name (customer or walk-in from booking)
  def customer_display_name
    return customer.display_name if customer.present?

    # For walk-in customers, get name from related booking
    return related_booking.customer_name if related_booking&.customer_name.present?

    'Walk-in Customer'
  end

  # Get customer address (customer or walk-in from booking)
  def customer_address
    return customer.address if customer&.address.present?

    # For walk-in customers, get address from related booking
    return related_booking.delivery_address if related_booking&.delivery_address.present?

    'Walk-in Address'
  end

  # Get customer mobile (customer or walk-in from booking)
  def customer_mobile
    return customer.mobile if customer&.mobile.present?

    # For walk-in customers, get mobile from related booking
    return related_booking.customer_phone if related_booking&.customer_phone.present?

    nil
  end

  # update_column (not save!) — this is called in a batch backfill loop over
  # every tokenless invoice on the public invoices index, and only the token
  # itself needs persisting, not a full validate+callback cycle per row.
  def generate_share_token!
    self.share_token = SecureRandom.urlsafe_base64(32)
    begin
      update_column(:share_token, share_token)
    rescue ActiveRecord::RecordNotUnique
      self.share_token = nil
      retry
    end
    share_token
  end

  def formatted_number
    invoice_number
  end

  def customer_name
    customer&.full_name.to_s
  end

  def customer_phone
    customer&.mobile
  end

  def customer_email
    customer&.email
  end

  def overdue?
    due_date && due_date < Date.current && payment_status != 'fully_paid'
  end

  def remaining_amount
    total_amount - (paid_amount || 0)
  end

  def paid_percentage
    return 0 if total_amount.zero?
    ((paid_amount || 0) / total_amount * 100).round(2)
  end

  def fully_paid?
    payment_status == 'fully_paid' || remaining_amount <= 0
  end

  def partially_paid?
    payment_status == 'partially_paid' || (paid_amount && paid_amount > 0 && paid_amount < total_amount)
  end

  # Records a payment of `amount` against this invoice: partially_paid while a
  # balance remains, fully_paid once it's settled. The originating booking's
  # payment_status follows via sync_booking_payment_status. Returns the
  # remaining balance. Notes are only kept if invoices ever get a notes column
  # (they have none today, which used to crash partial payments with notes).
  def record_payment!(amount, notes: nil)
    amount = amount.to_d
    new_paid_amount = (paid_amount || 0) + amount
    raise ArgumentError, 'Payment amount exceeds remaining invoice amount' if new_paid_amount > total_amount

    transaction do
      if new_paid_amount >= total_amount
        update!(paid_amount: total_amount, payment_status: :fully_paid, status: :paid, paid_at: Time.current)
      else
        update!(paid_amount: new_paid_amount, payment_status: :partially_paid)
      end

      if notes.present? && has_attribute?(:notes)
        payment_note = "Payment of ₹#{amount} on #{Time.current.strftime('%Y-%m-%d %H:%M')} - #{notes}"
        update!(notes: [self.notes.presence, payment_note].compact.join("\n"))
      end
    end

    total_amount - paid_amount
  end

  # Keeps the originating Booking's booking_items in step with this invoice's
  # invoice_items (products/quantities/prices), so editing line items from either
  # screen propagates to the other. Mirrors Booking#sync_invoice_items_from_booking.
  def sync_booking_items_from_invoice
    return if invoice_number.blank?

    booking = Booking.find_by(invoice_number: invoice_number)
    return unless booking

    booking.rebuild_items_from_invoice!(self)
  rescue => e
    Rails.logger.error "Failed to sync booking items from invoice ##{id}: #{e.message}"
  end

  # Rebuilds this invoice's line items from a booking's current booking_items.
  # Invoice items carry no stock side effects, so a full destroy/recreate is safe.
  # Called by Booking#sync_invoice_items_from_booking.
  def rebuild_items_from_booking!(booking)
    return if items_match_booking?(booking)

    transaction do
      invoice_items.destroy_all

      booking.booking_items.includes(:product, :product_variant).each do |bi|
        next unless bi.product

        unit_price = booking.invoice_unit_price_for(bi)
        invoice_items.create!(
          product: bi.product,
          product_variant: bi.product_variant,
          quantity: bi.quantity,
          unit_price: unit_price,
          total_amount: bi.quantity.to_f * unit_price,
          original_unit_price: booking.invoice_list_unit_price_for(bi),
          discount_type: bi.discount_type.presence,
          discount_value: bi.discount_type.present? ? bi.discount_value : nil,
          discount_amount: bi.discount_amount,
          description: "#{bi.product.name} - Booking ##{booking.booking_number} (#{booking.booking_date.strftime('%d %b %Y')})"
        )
      end

      update!(delivery_charge: booking.shipping_charges.to_f)
    end
  rescue => e
    Rails.logger.error "Failed to rebuild invoice ##{id} items from booking ##{booking.id}: #{e.message}"
  end

  def items_match_booking?(booking)
    current = invoice_items.map { |i| [i.product_id, i.product_variant_id, i.quantity.to_f.round(3), i.unit_price.to_f.round(2), i.discount_type.presence, i.discount_value.to_f] }.sort_by { |row| row.map(&:to_s) }
    target = booking.booking_items.filter_map do |bi|
      next unless bi.product_id
      [bi.product_id, bi.product_variant_id, bi.quantity.to_f.round(3), booking.invoice_unit_price_for(bi).round(2), bi.discount_type.presence, (bi.discount_type.present? ? bi.discount_value.to_f : 0.0)]
    end.sort_by { |row| row.map(&:to_s) }

    current == target && delivery_charge.to_f.round(2) == booking.shipping_charges.to_f.round(2)
  end

  private

  def generate_invoice_number
    return if invoice_number.present?

    self.invoice_number = Invoice.next_invoice_number(invoice_date || Date.current)
  end

  public

  # ── Invoice numbering ────────────────────────────────────────────────
  # Format: DNINV + MM (invoice month) + YY (invoice year) + 5-digit serial,
  # e.g. DNINV042600001 = April 2026, serial 1.
  # The serial runs for the whole Indian financial year (1 Apr – 31 Mar) and
  # only resets on 1 April; MM/YY are just the invoice's month and year.
  #   Apr 2026 1st → DNINV042600001, May → DNINV0526000NN (continues), …
  #   Jan 2027     → DNINV0127NNNNN, … 1 Apr 2027 → DNINV042700001.
  INVOICE_PREFIX = "DNINV".freeze
  # Serial already used in a financial year before the DNINV format went live.
  # FY 2026-27: last old-format invoice was INV-12-00143, so the first DNINV
  # invoice is DNINV122600144 and the series continues (Jan 2027 → DNINV0127…).
  SERIAL_CARRY_FORWARD = { Date.new(2026, 4, 1) => 143 }.freeze

  INVOICE_NUMBER_REGEX = /\A#{INVOICE_PREFIX}(\d{2})(\d{2})(\d{5,})\z/

  def self.financial_year_range(date)
    date = date.to_date
    start_year = date.month >= 4 ? date.year : date.year - 1
    Date.new(start_year, 4, 1)..Date.new(start_year + 1, 3, 31)
  end

  # Next number for an invoice dated +date+. Serialised with a transaction-level
  # advisory lock so two invoices created at once can't get the same serial.
  def self.next_invoice_number(date = Date.current)
    date = (date || Date.current).to_date
    fy   = financial_year_range(date)

    connection.execute("SELECT pg_advisory_xact_lock(#{connection.quote(42_0401)})") if connection.transaction_open?

    in_fy = where("COALESCE(invoices.invoice_date, invoices.created_at::date) BETWEEN ? AND ?", fy.first, fy.last)

    max_serial = in_fy.where("invoice_number ~ ?", "^#{INVOICE_PREFIX}[0-9]{9,}$")
                      .pluck(Arel.sql("MAX(CAST(SUBSTRING(invoice_number FROM #{INVOICE_PREFIX.length + 5}) AS INTEGER))"))
                      .first.to_i

    serial = [max_serial, SERIAL_CARRY_FORWARD.fetch(fy.first, 0)].max + 1
    candidate = format_invoice_number(date, serial)
    candidate = format_invoice_number(date, serial += 1) while exists?(invoice_number: candidate)
    candidate
  end

  def self.format_invoice_number(date, serial)
    "#{INVOICE_PREFIX}#{date.strftime('%m%y')}#{serial.to_s.rjust(5, '0')}"
  end

  # Kept for older callers (invoice_check): month of the current/given year.
  def self.generate_invoice_number_for_month(month, year = Date.current.year)
    next_invoice_number(Date.new(year, month.to_i, 1))
  end

  private

  def generate_share_token
    return if share_token.present?
    self.share_token = SecureRandom.urlsafe_base64(32)
  end

  private

  def calculate_total_from_items
    # Only recalculate if invoice_items are present and changed
    if invoice_items.any? || (respond_to?(:invoice_items_attributes) && invoice_items_attributes.present?)
      new_total = 0

      # Calculate from existing items
      invoice_items.each do |item|
        next if item.marked_for_destruction?
        new_total += item.quantity.to_f * item.unit_price.to_f * (1 + item.gst_rate / 100)
      end

      # Add new items from nested attributes if present
      if respond_to?(:invoice_items_attributes) && invoice_items_attributes.present?
        invoice_items_attributes.each do |_, attrs|
          next if attrs['_destroy'] == '1' || attrs[:_destroy] == '1'
          next if attrs['id'].present? || attrs[:id].present? # Skip existing items already counted

          quantity = (attrs['quantity'] || attrs[:quantity] || 0).to_f
          unit_price = (attrs['unit_price'] || attrs[:unit_price] || 0).to_f
          line = InvoiceItem.new(quantity: quantity,
                                 product_id: attrs['product_id'] || attrs[:product_id],
                                 product_variant_id: attrs['product_variant_id'] || attrs[:product_variant_id])
          new_total += quantity * unit_price * (1 + line.gst_rate / 100)
        end
      end

      self.total_amount = [new_total + delivery_charge.to_f - discount_amount.to_f, 0].max if new_total > 0
    end
  end
end
