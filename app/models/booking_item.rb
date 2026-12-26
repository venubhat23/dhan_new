class BookingItem < ApplicationRecord
  include DashboardCacheBust
  include BulkGstExemption
  belongs_to :booking, counter_cache: true
  belongs_to :product
  belongs_to :product_variant, optional: true

  DISCOUNT_TYPES = %w[percentage fixed].freeze

  has_many :credit_note_items, dependent: :restrict_with_error

  # Optional override for the stock-movement note written by restore_product_stock.
  attr_accessor :restock_note

  validates :quantity, presence: true, numericality: { greater_than: 0 }
  validates :price, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :discount_type, inclusion: { in: DISCOUNT_TYPES }, allow_nil: true, allow_blank: true
  validates :discount_value, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validate :check_stock_availability

  before_validation :normalize_discount
  before_save :calculate_total
  after_create :reduce_product_stock
  after_update :handle_quantity_change, if: -> { saved_change_to_quantity? && !line_target_changed_on_save? }
  after_update :handle_line_target_change, if: :line_target_changed_on_save?
  after_destroy :restore_product_stock

  # GST % billed on this line (0 for non-GST products and bulk-exempt lines).
  def gst_rate
    return 0.0 unless gst_charged?

    product.gst_percentage.to_f
  end

  # Unit price actually charged before the line discount. `price` stays the
  # normal tax-inclusive list price; a bulk-exempt line (> 25 kg) drops the GST
  # part from it (₹25 @ 5% → ₹23.75) and is billed with no tax.
  def charged_unit_price
    return price.to_f unless bulk_gst_exempt?

    (price.to_f * (100 - product.gst_percentage.to_f) / 100).round(2)
  end

  # Gross (pre-line-discount) tax-inclusive total for this line.
  def gross_line_total
    (charged_unit_price * quantity.to_f).round(2)
  end

  # Rupee value taken off this line by its per-product discount (percentage or
  # fixed), computed against the tax-inclusive gross and capped at that gross.
  def line_discount_amount
    return 0.0 if discount_type.blank? || discount_value.to_f <= 0

    raw = case discount_type
          when 'percentage' then gross_line_total * discount_value.to_f / 100.0
          when 'fixed'      then discount_value.to_f
          else 0.0
          end

    [raw, gross_line_total].min.round(2)
  end

  # Tax-inclusive unit price after the per-product discount is applied.
  def discounted_unit_price
    return charged_unit_price if quantity.to_f <= 0

    (charged_unit_price - line_discount_amount / quantity.to_f)
  end

  # Put `qty` units of this line back into stock because the customer returned
  # them (Credit Note). Uses the same batch / store-inventory / variant logic as
  # removing the line, without changing the booking line itself.
  def restock_return!(qty, note: nil)
    return if qty.to_f <= 0

    returned = BookingItem.new(
      booking: booking,
      product_id: product_id,
      product_variant_id: product_variant_id,
      quantity: qty
    )
    returned.restock_note = note
    returned.send(:restore_product_stock)
  end

  def calculate_total
    self.discount_amount = line_discount_amount
    self.total = (gross_line_total - discount_amount.to_f).round(2)
  end

  private

  def normalize_discount
    # The edit form no longer offers "None" — a % / ₹ type with a blank or 0
    # value just means no discount, so store it as none (keeps untouched lines
    # unchanged on save instead of flipping nil → 'percentage').
    self.discount_type = nil if discount_type.blank? || discount_value.to_f <= 0
    self.discount_value = nil if discount_type.nil?
  end

  def check_stock_availability
    return unless quantity.present? && product.present?
    # Stock for an existing line was already allocated on create; a save that
    # doesn't change quantity (e.g. a price fix) must not re-check it.
    # A swapped product/variant is a fresh allocation against the new line, so
    # the full quantity is checked and the old quantity is not credited back.
    retargeted = persisted? && (product_id_changed? || product_variant_id_changed?)
    return if persisted? && !quantity_changed? && !retargeted

    available_stock =
      if booking_store_id.present?
        # Same figure the picker shows (store_inventories row first, batches as fallback).
        booking.store.available_stock_for(product_id, (product_variant_id if product.has_multiple_quantities?)).to_f
      elsif central_variant_line?
        product_variant.available_stock.to_f
      else
        stock_batches_scope.sum(:quantity_remaining)
      end

    if persisted? && quantity_changed? && !retargeted
      available_stock += quantity_was
    end

    if quantity > available_stock
      store_label = booking_store_id.present? ? 'in this store' : 'in stock'
      errors.add(:quantity, "only #{available_stock.to_i} units available #{store_label}")
    end
  end

  def reduce_product_stock
    return unless quantity.present? && product.present?

    current_stock = stock_batches_scope.sum(:quantity_remaining)
    remaining_to_allocate = quantity.to_f

    stock_batches_scope.each do |batch|
      break if remaining_to_allocate <= 0

      if batch.quantity_remaining > 0
        allocation = [remaining_to_allocate, batch.quantity_remaining].min
        batch.quantity_remaining -= allocation
        remaining_to_allocate -= allocation
        batch.status = 'exhausted' if batch.quantity_remaining <= 0
        batch.save!

        Rails.logger.info "Allocated #{allocation} units from Batch ##{batch.id} (store: #{batch.store_id.inspect})"
      end
    end

    new_stock = stock_batches_scope.reload.sum(:quantity_remaining)
    product.update_column(:stock, product.total_batch_stock)
    adjust_store_inventory(-quantity.to_f)
    adjust_variant_stock(-quantity.to_f)

    store_note = booking_store_id.present? ? " at #{booking.store.name}" : ''
    product.stock_movements.create!(
      reference_type: 'booking',
      reference_id: booking.id,
      movement_type: 'consumed',
      quantity: -quantity.to_f,
      stock_before: current_stock,
      stock_after: new_stock,
      notes: "Stock consumed for booking#{store_note}: #{product.name} (Qty: #{quantity})"
    )

    Rails.logger.info "Reduced stock for Product ##{product.id} by #{quantity}. New store stock: #{new_stock}"
  end

  def handle_quantity_change
    return unless quantity_previously_changed? && product.present?

    old_quantity = quantity_previously_was || 0
    new_quantity = quantity
    quantity_difference = new_quantity - old_quantity
    current_stock = stock_batches_scope.sum(:quantity_remaining)

    if quantity_difference > 0
      remaining_to_allocate = quantity_difference.to_f

      stock_batches_scope.each do |batch|
        break if remaining_to_allocate <= 0

        if batch.quantity_remaining > 0
          allocation = [remaining_to_allocate, batch.quantity_remaining].min
          batch.quantity_remaining -= allocation
          remaining_to_allocate -= allocation
          batch.status = 'exhausted' if batch.quantity_remaining <= 0
          batch.save!
        end
      end
    elsif quantity_difference < 0
      quantity_to_restore = quantity_difference.abs.to_f

      restore_scope.reverse_each do |batch|
        break if quantity_to_restore <= 0

        if batch.status == 'exhausted'
          batch.quantity_remaining += quantity_to_restore
          batch.status = 'active'
          batch.save!
          break
        elsif batch.status == 'active'
          batch.quantity_remaining += quantity_to_restore
          batch.save!
          break
        end
      end
    end

    new_stock = stock_batches_scope.reload.sum(:quantity_remaining)
    product.update_column(:stock, product.total_batch_stock)
    adjust_store_inventory(-quantity_difference.to_f)
    adjust_variant_stock(-quantity_difference.to_f)

    # Create stock movement record for the change
    if quantity_difference != 0
      movement_type = quantity_difference > 0 ? 'consumed' : 'adjusted'
      movement_quantity = quantity_difference > 0 ? -quantity_difference.abs : quantity_difference.abs

      product.stock_movements.create!(
        reference_type: 'booking',
        reference_id: booking.id,
        movement_type: movement_type,
        quantity: movement_quantity,
        stock_before: current_stock,
        stock_after: new_stock,
        notes: "Booking item quantity changed from #{old_quantity} to #{new_quantity}"
      )
    end
  end

  def line_target_changed_on_save?
    saved_change_to_product_id? || saved_change_to_product_variant_id?
  end

  # The product (or variant) on an existing line was swapped in the edit form:
  # give the old line's quantity back to the old product/variant's stock, then
  # allocate the (possibly new) quantity from the new one — exactly what a
  # destroy + create of the line would do.
  def handle_line_target_change
    old_line = BookingItem.new(
      booking: booking,
      product_id: product_id_before_last_save,
      product_variant_id: product_variant_id_before_last_save,
      quantity: quantity_before_last_save
    )
    old_line.send(:restore_product_stock) if old_line.product.present?

    reduce_product_stock
  end

  def restore_product_stock
    return unless quantity.present? && product.present?

    current_stock = stock_batches_scope.sum(:quantity_remaining)
    quantity_to_restore = quantity.to_f

    restore_scope.reverse_each do |batch|
      break if quantity_to_restore <= 0

      if batch.status == 'exhausted'
        batch.quantity_remaining += quantity_to_restore
        batch.status = 'active'
        batch.save!
        break
      elsif batch.status == 'active'
        batch.quantity_remaining += quantity_to_restore
        batch.save!
        break
      end
    end

    new_stock = stock_batches_scope.reload.sum(:quantity_remaining)
    product.update_column(:stock, product.total_batch_stock)
    adjust_store_inventory(quantity.to_f)
    adjust_variant_stock(quantity.to_f)

    product.stock_movements.create!(
      reference_type: 'booking',
      reference_id: booking.id,
      movement_type: 'adjusted',
      quantity: quantity.to_f,
      stock_before: current_stock,
      stock_after: new_stock,
      notes: restock_note.presence || "Stock restored from cancelled booking item: #{product.name} (Qty: #{quantity})"
    )

    Rails.logger.info "Restored stock for Product ##{product.id} by #{quantity}. New stock: #{new_stock}"
  end

  def booking_store_id
    booking&.store_id
  end

  # A store booking moves that store's store_inventories row(s) by the quantity
  # sold/returned. The row, not the batches, is the store's on-hand figure when
  # one exists (Store#available_stock_for) and is often higher than its batches,
  # so it must move by the delta rather than be reset to the batch total.
  # No-op without a row: the batches moved above are the figure then.
  def adjust_store_inventory(delta)
    return if booking_store_id.blank? || delta.zero?

    rows = StoreInventory.where(store_id: booking_store_id, product_id: product_id)
    variant_rows = rows.where(product_variant_id: product_variant_id) if product_variant_id.present? && product.has_multiple_quantities?
    rows = variant_rows if variant_rows&.exists?
    rows = rows.order(Arel.sql('product_variant_id NULLS FIRST'), :id).to_a
    return if rows.empty?

    if delta.positive?
      rows.first.update_column(:quantity, rows.first.quantity + delta)
      return
    end

    to_take = -delta
    rows.each do |row|
      taken = [to_take, [row.quantity, 0].max].min
      row.update_column(:quantity, row.quantity - taken) if taken.positive?
      to_take -= taken
      break unless to_take.positive?
    end
  end

  # A central (no store) sale of a specific variant. The variant's own
  # available_stock is the on-hand figure for these — Product::REAL_STOCK_SQL,
  # Product Summary, the booking picker and
  # Admin::BookingsController#validate_stock_availability all read it — so it
  # is what gets checked and moved, not the product's pooled batch total (which
  # mixes every variant's batches and drifts from the variant figures).
  def central_variant_line?
    product_variant_id.present? && product&.has_multiple_quantities? && booking_store_id.blank?
  end

  def adjust_variant_stock(delta)
    return unless central_variant_line? && product_variant && delta != 0

    product_variant.reload
    product_variant.update_column(:available_stock, [(product_variant.available_stock.to_f + delta).round, 0].max)
  end

  # Batches this line draws from / restores to. A store booking stays within
  # that store's batches; every other line stays within central (store_id NULL)
  # batches — the figure Product Summary's Main Store column and the booking
  # validation read — so a removed line can't land in a store's batch and leave
  # Main Store stock unchanged. Central variant lines also only touch their own
  # variant's batches (or untagged ones, e.g. a variant's initial stock batch),
  # never a sibling variant's.
  def line_batches
    scope = product.stock_batches
    return scope.where(store_id: booking_store_id) if booking_store_id.present?

    scope = scope.central
    central_variant_line? ? scope.where(product_variant_id: [product_variant_id, nil]) : scope
  end

  def stock_batches_scope
    line_batches.active.order(:batch_date, :created_at)
  end

  def restore_scope
    line_batches.order(:batch_date, :created_at)
  end
end
