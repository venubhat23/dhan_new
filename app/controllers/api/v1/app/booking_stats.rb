# The detail behind the app home screen's "Total revenue" and "Pending delivery"
# cards, sent as the extra `stats` key of GET /bookings. Same rules as the cards,
# but worked out from every matching booking instead of only the current page.
module Api::V1::App::BookingStats
  # What the app's "Pending delivery" card counts.
  PENDING_DELIVERY_STATUSES = %w[ordered_and_delivery_pending reconfirm_order].freeze
  CLOSED_STATUSES = %w[cancelled returned refund].freeze
  UPCOMING_BUCKETS = %w[overdue today tomorrow later no_date].freeze

  private

  def booking_stats(scope)
    bookings = load_bookings(scope)
    { total_revenue: revenue_stats(bookings),
      pending_delivery: pending_delivery_stats(bookings.select { |b| PENDING_DELIVERY_STATUSES.include?(b.status) }) }
  end

  def revenue_stats(bookings)
    bookings = bookings.sort_by { |b| [booked_at(b), b.id] }.reverse
    items = bookings.flat_map { |b| b.booking_items.to_a }
    closed, live = bookings.partition { |b| CLOSED_STATUSES.include?(b.status) }
    total = sum_total(bookings)

    {
      summary: amounts(bookings).merge(
        average_booking_amount: bookings.any? ? money(total / bookings.size) : 0.0,
        highest_booking_amount: money(bookings.map { |b| b.total_amount.to_f }.max),
        first_booking_date: bookings.last && booked_at(bookings.last).to_date.iso8601,
        last_booking_date: bookings.first && booked_at(bookings.first).to_date.iso8601,
        # total_amount above includes cancelled / returned / refund bookings, like the card.
        closed_bookings_count: closed.size,
        closed_bookings_amount: money(sum_total(closed)),
        amount_without_closed: money(sum_total(live))
      ),
      calculation: revenue_calculation(bookings, items, total),
      by_period: revenue_by_period(bookings),
      by_month: breakdown(bookings) { |b| month = booked_at(b).strftime('%Y-%m'); [month, booked_at(b).strftime('%b %Y')] }
                  .sort_by { |r| r[:key] }.reverse,
      by_day: breakdown(bookings) { |b| day = booked_at(b).to_date; [day.iso8601, day.strftime('%d %b %Y')] }
                .sort_by { |r| r[:key] }.reverse,
      by_status: breakdown(bookings) { |b| [b.status, Booking.status_label(b.status)] },
      by_payment_status: breakdown(bookings) { |b| [b.payment_status, b.payment_status.to_s.humanize.presence || 'Unknown'] },
      by_paid_via: breakdown(bookings.select(&:payment_status_paid?)) { |b| [b.paid_via, b.paid_via.present? ? Booking::PAID_VIA_OPTIONS.fetch(b.paid_via, b.paid_via) : 'Not recorded'] },
      by_booked_by: breakdown(bookings) { |b| [b.booked_by, b.booked_by.to_s.humanize.presence || 'Unknown'] },
      by_store: breakdown(bookings) { |b| [b.store_id, b.store&.name || 'No store'] },
      by_customer: breakdown(bookings) { |b| customer_key(b) },
      by_category: item_breakdown(items) { |i| [i.product&.category_id, i.product&.category&.name || 'No category'] },
      by_product: product_breakdown(items),
      records: bookings.map { |b| revenue_record(b) }
    }
  end

  def pending_delivery_stats(bookings)
    # Earliest delivery first, bookings without a delivery date last (oldest first).
    bookings = bookings.sort_by do |b|
      [b.expected_delivery_date || Date.new(9999), b.expected_delivery_time.presence || '99:99', booked_at(b), b.id]
    end
    by_bucket = bookings.group_by { |b| delivery_bucket(b) }

    {
      summary: amounts(bookings).merge(
        overdue: by_bucket.fetch('overdue', []).size,
        due_today: by_bucket.fetch('today', []).size,
        no_delivery_date: by_bucket.fetch('no_date', []).size,
        no_delivery_person: bookings.count { |b| b.delivery_person_id.nil? },
        oldest_pending_days: bookings.map { |b| days_pending(b) }.max || 0
      ),
      by_status: breakdown(bookings) { |b| [b.status, Booking.status_label(b.status)] },
      by_delivery_date: UPCOMING_BUCKETS.map { |k| { key: k, label: k.humanize }.merge(amounts(by_bucket.fetch(k, []))) },
      by_payment_status: breakdown(bookings) { |b| [b.payment_status, b.payment_status.to_s.humanize.presence || 'Unknown'] },
      by_delivery_person: breakdown(bookings) { |b| [b.delivery_person_id, b.delivery_person&.display_name || 'Not assigned'] },
      by_area: breakdown(bookings) { |b| area = b.customer&.try(:landmark).presence; [area, area || 'No area'] },
      by_customer: breakdown(bookings) { |b| customer_key(b) },
      products_to_deliver: product_breakdown(bookings.flat_map { |b| b.booking_items.to_a }),
      records: bookings.map { |b| pending_record(b) }
    }
  end

  def load_bookings(scope)
    rows = scope.includes(:customer, :delivery_person, :store,
                          booking_items: [:product_variant, { product: :category }]).to_a
    invoices = Invoice.where(invoice_number: rows.filter_map(&:invoice_number)).index_by(&:invoice_number)
    @booking_invoice_cache = rows.to_h { |b| [b.id, invoices[b.invoice_number]] }
    rows
  end

  # ---- totals --------------------------------------------------------------

  def booked_at(b) = b.booking_date || b.created_at

  def sum_total(bookings) = bookings.sum { |b| b.total_amount.to_f }

  def amounts(bookings)
    total = sum_total(bookings)
    paid = bookings.sum { |b| booking_paid_amount(b) }
    { bookings_count: bookings.size, total_amount: money(total), paid_amount: money(paid), due_amount: money(total - paid) }
  end

  # [{ key:, label:, bookings_count:, total_amount:, paid_amount:, due_amount: }], biggest first.
  # The block returns [key, label] for a booking.
  def breakdown(bookings, &block)
    bookings.group_by(&block)
            .map { |(key, label), rows| { key: key, label: label }.merge(amounts(rows)) }
            .sort_by { |r| -r[:total_amount] }
  end

  def item_breakdown(items, &block)
    items.group_by(&block).map do |(key, label), rows|
      { key: key, label: label, bookings_count: rows.map(&:booking_id).uniq.size, total_amount: money(rows.sum { |i| i.total.to_f }) }
    end.sort_by { |r| -r[:total_amount] }
  end

  def product_breakdown(items)
    items.group_by { |i| [i.product_id, i.product_variant_id] }.map do |(product_id, variant_id), rows|
      line = booking_item_json(rows.first)
      { product_id: product_id, product_variant_id: variant_id, name: line[:name], unit: line[:unit],
        quantity: rows.sum { |i| i.quantity.to_f }.round(2), bookings_count: rows.map(&:booking_id).uniq.size,
        total_amount: money(rows.sum { |i| i.total.to_f }) }
    end.sort_by { |r| -r[:total_amount] }
  end

  # items_total - booking_discount + delivery_charges + other_difference = total_revenue.
  # other_difference is normally 0: it shows bookings whose saved total does not
  # match their item lines.
  def revenue_calculation(bookings, items, total)
    items_total = items.sum { |i| i.total.to_f }
    discount = bookings.sum { |b| b.discount_amount.to_f }
    shipping = bookings.sum { |b| b.shipping_charges.to_f }
    {
      items_total: money(items_total),
      booking_discount: money(discount),
      delivery_charges: money(shipping),
      other_difference: money(total - (items_total - discount + shipping)),
      total_revenue: money(total),
      gst_included: money(bookings.sum { |b| b.tax_amount.to_f }),
      item_discount_already_taken_off: money(items.sum { |i| i.discount_amount.to_f }),
      formula: 'items_total - booking_discount + delivery_charges + other_difference = total_revenue'
    }
  end

  def revenue_by_period(bookings)
    today = Date.current
    last_month = today.prev_month
    { today: today..today, yesterday: today.yesterday..today.yesterday, this_week: today.all_week,
      this_month: today.all_month, last_month: last_month.all_month }
      .transform_values { |range| amounts(bookings.select { |b| range.cover?(booked_at(b).to_date) }) }
  end

  def customer_key(b)
    # Walk-in bookings have no customer record: keep them apart by name.
    [b.customer_id, b.customer_id ? (b.customer&.display_name || b.customer_name) : (b.customer_name.presence || 'No customer')]
  end

  # ---- records -------------------------------------------------------------

  # The normal booking JSON plus its items and how its total was made.
  def revenue_record(b)
    inv = booking_invoice(b)
    booking_json(b).merge(
      booked_by: b.booked_by, is_b2b: b.is_b2b,
      subtotal: money(b.subtotal), tax_amount: money(b.tax_amount), discount_amount: money(b.discount_amount),
      shipping_charges: money(b.shipping_charges),
      paid_at: inv&.paid_at&.iso8601,
      items: b.booking_items.map { |i| booking_item_json(i) }
    )
  end

  def pending_record(b)
    date = b.expected_delivery_date
    revenue_record(b).merge(
      notes: b.notes,
      days_pending: days_pending(b),
      delivery_due: delivery_bucket(b),
      days_overdue: date ? [(Date.current - date).to_i, 0].max : 0,
      location: location_json(b)
    )
  end

  def days_pending(b) = [(Date.current - booked_at(b).to_date).to_i, 0].max

  def delivery_bucket(b)
    date = b.expected_delivery_date
    return 'no_date' unless date

    today = Date.current
    if date < today then 'overdue'
    elsif date == today then 'today'
    elsif date == today.tomorrow then 'tomorrow'
    else 'later'
    end
  end
end
