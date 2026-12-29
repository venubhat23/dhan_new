# Bookings list query and the JSON actions behind its modals, shared by
# Admin::BookingsController and StoreAdmin::BookingsController (which also share
# the admin/bookings views).
module BookingListActions
  extend ActiveSupport::Concern

  # Partial (or settling) payment from the bookings list. The amount is tracked
  # on the booking's Invoice (generated now if the booking has none yet), whose
  # payment_status callback then moves the booking to partially_paid / paid.
  def partial_payment
    amount = params[:amount].to_f
    if amount <= 0
      render json: { success: false, error: 'Please enter a valid payment amount' }, status: :bad_request
      return
    end

    invoice = Invoice.find_by(invoice_number: @booking.invoice_number) if @booking.invoice_generated? && @booking.invoice_number.present?
    invoice ||= generate_immediate_invoice_for_booking(@booking)
    unless invoice
      render json: { success: false, error: 'Could not find or generate an invoice for this booking' }, status: :unprocessable_entity
      return
    end

    remaining_amount = invoice.record_payment!(amount)
    flash[:payment_thanks_booking_id] = @booking.id # shown after the list reloads
    render json: {
      success: true,
      message: remaining_amount <= 0 ? 'Booking marked as fully paid' : 'Partial payment recorded',
      paid_amount: invoice.paid_amount,
      remaining_amount: remaining_amount
    }
  rescue ArgumentError => e
    render json: { success: false, error: e.message }, status: :bad_request
  rescue => e
    Rails.logger.error "Booking partial payment error: #{e.message}"
    render json: { success: false, error: "Error processing payment: #{e.message}" }, status: :internal_server_error
  end

  # Set or clear (blank value) the date from the bookings list / show page modal.
  # update_columns because a plain save would recalculate totals and re-sync the
  # invoice, none of which a delivery date affects.
  def update_delivery_date
    raw_date = params[:expected_delivery_date].to_s.strip
    delivery_date = raw_date.present? ? Date.iso8601(raw_date) : nil

    # Optional 24h "HH:MM"; only kept when there is a date.
    raw_time = params[:expected_delivery_time].to_s.strip
    delivery_time = nil
    if delivery_date && raw_time.present?
      match = raw_time.match(/\A([01]\d|2[0-3]):([0-5]\d)\z/)
      unless match
        return render json: { success: false, error: 'Please enter a valid time' }, status: :unprocessable_entity
      end
      delivery_time = raw_time
    end

    @booking.update_columns(expected_delivery_date: delivery_date, expected_delivery_time: delivery_time,
                            updated_at: Time.current)
    render json: { success: true, expected_delivery_date: delivery_date&.iso8601,
                   expected_delivery_time: delivery_time }
  rescue Date::Error
    render json: { success: false, error: 'Please enter a valid date' }, status: :unprocessable_entity
  end

  # Mark the invoice as sent to the customer (sent=1) or still to be sent.
  # update_columns for the same reason as update_delivery_date.
  def update_invoice_sent
    sent = params[:sent].to_s == '1'
    @booking.update_columns(invoice_sent_at: (Time.current if sent), updated_at: Time.current)
    render json: { success: true, booking_id: @booking.id, sent: sent, label: @booking.invoice_sent_label }
  end

  # Active delivery people for the list's Assign Delivery modal, each with the
  # number of open bookings they already have.
  def delivery_people_options
    open_counts = Booking.where(status: Booking::OPEN_DELIVERY_STATUSES).where.not(delivery_person_id: nil)
                         .group(:delivery_person_id).count
    people = DeliveryPerson.active.order(:first_name, :last_name).map do |dp|
      { id: dp.id, name: dp.full_name, mobile: dp.mobile, open_count: open_counts[dp.id].to_i }
    end
    render json: { success: true, delivery_people: people }
  end

  # Assign the ticked bookings to one delivery person. Same columns as
  # assign_delivery_person; the delivery app lists bookings by
  # delivery_person_id, so they show there right away.
  def bulk_assign_delivery_person
    dp = DeliveryPerson.active.find_by(id: params[:delivery_person_id])
    return render json: { success: false, error: 'Please choose an active delivery person.' }, status: :unprocessable_entity unless dp

    ids = Array(params[:booking_ids]).compact_blank.uniq
    assigned = bulk_assignable_bookings.where(id: ids, status: Booking::OPEN_DELIVERY_STATUSES)
                                       .update_all(delivery_person_id: dp.id, delivery_person: dp.full_name,
                                                   delivery_contact: dp.mobile, updated_at: Time.current)
    if assigned.zero?
      return render json: { success: false, error: 'None of the selected bookings are open for delivery.' }, status: :unprocessable_entity
    end

    message = "#{helpers.pluralize(assigned, 'booking')} assigned to #{dp.full_name}."
    skipped = ids.size - assigned
    message += " #{skipped} skipped (already closed)." if skipped.positive?
    render json: { success: true, assigned: assigned, skipped: skipped, message: message }
  end

  private

  def load_bookings_list(base_scope)
    # Build filtered scope
    @bookings = base_scope.recent

    if params[:search].present?
      # ILIKE so "pooja" finds "Pooja"; also match the linked customer's name,
      # since the list shows customer.display_name ahead of booking.customer_name.
      term = "%#{params[:search].strip}%"
      @bookings = @bookings.where(
        "bookings.booking_number ILIKE :t OR bookings.customer_name ILIKE :t OR bookings.customer_email ILIKE :t " \
        "OR bookings.customer_phone ILIKE :t OR bookings.customer_id IN (SELECT id FROM customers WHERE full_name ILIKE :t OR mobile ILIKE :t) " \
        "OR bookings.id IN (SELECT bi.booking_id FROM booking_items bi JOIN products p ON p.id = bi.product_id WHERE p.name ILIKE :t)",
        t: term
      )
    end
    @bookings = @bookings.where(status: Booking.status_filter_values(params[:status]))           if params[:status].present? && params[:status].strip != ''
    @bookings = @bookings.where(created_at: params[:date_from]..params[:date_to]) if params[:date_from].present? && params[:date_to].present?
    if params[:customer_id].present? && params[:customer_id].strip != ''
      # Bookings keyed in with a typed name/phone but never linked to the customer
      # record (customer_id NULL) still belong to them — match those by the last
      # 10 digits of the phone so formats like "+91 91104 06710" line up.
      filter_customer = Customer.find_by(id: params[:customer_id])
      mobile_digits = filter_customer&.mobile.to_s.gsub(/\D/, '').last(10)
      @bookings =
        if mobile_digits.length == 10
          @bookings.where(
            "bookings.customer_id = :id OR (bookings.customer_id IS NULL AND RIGHT(REGEXP_REPLACE(bookings.customer_phone, '\\D', '', 'g'), 10) = :m)",
            id: filter_customer.id, m: mobile_digits
          )
        else
          @bookings.where(customer_id: params[:customer_id])
        end
    end
    @bookings = @bookings.where(is_b2b: true)                      if params[:b2b] == '1'
    @bookings = @bookings.where(booked_by: params[:booked_by])     if params[:booked_by].present? && params[:booked_by].strip != ''
    @bookings = @bookings.where(payment_status: params[:payment_status]) if params[:payment_status].present? && params[:payment_status].strip != ''
    @bookings = @bookings.where(status: Booking::PENDING_ORDER_STATUSES) if params[:delivery_pending] == '1'
    @bookings = @bookings.invoice_sent       if params[:invoice_sent] == 'sent'
    @bookings = @bookings.invoice_to_be_sent if params[:invoice_sent] == 'pending'

    # FP = paid bookings sink to the bottom (unpaid first); FUP = unpaid sink
    # (paid first). Within each group the usual newest-first order is kept.
    if %w[fp fup].include?(params[:pay_sort])
      paid_rank = params[:pay_sort] == 'fp' ? "CASE WHEN bookings.payment_status = 'paid' THEN 1 ELSE 0 END" :
                                              "CASE WHEN bookings.payment_status = 'paid' THEN 0 ELSE 1 END"
      @bookings = @bookings.reorder(Arel.sql(paid_rank), Arel.sql('bookings.created_at DESC'))
    elsif %w[dd pd].include?(params[:pay_sort])
      # DD = oldest delivery date on top; bookings without a date go last.
      # PD = the same order, Delivery Pending only (a status picked in the
      # Status dropdown wins).
      if params[:pay_sort] == 'pd' && params[:status].blank?
        @bookings = @bookings.where(status: Booking::PENDING_ORDER_STATUSES)
      end
      @bookings = @bookings.reorder(Arel.sql('bookings.expected_delivery_date ASC NULLS LAST'),
                                    Arel.sql('bookings.expected_delivery_time ASC NULLS LAST'),
                                    Arel.sql('bookings.created_at ASC'))
    end

    # Pre-compute stats with a single GROUP BY — avoids 6 COUNT queries in the view
    stats_counts = @bookings.reorder('').group(:status).count
    @booking_stats = {
      draft:      stats_counts['draft'].to_i,
      pending:    stats_counts['ordered_and_delivery_pending'].to_i,
      processing: stats_counts.slice('confirmed', 'processing', 'packed').values.sum,
      shipped:    stats_counts.slice('shipped', 'shop_pickup', 'out_for_delivery').values.sum,
      completed:  stats_counts['completed'].to_i,
      issues:     (stats_counts['cancelled'].to_i + stats_counts['returned'].to_i)
    }
    # Keep @bookings_for_stats as the filtered scope (without includes) so view COUNT calls still work
    @bookings_for_stats = @bookings
    filtered_total = stats_counts.values.sum

    # Paginate with eager-loading only on the page being displayed
    @per_page = SystemSetting.default_pagination_per_page
    # booking_items dropped from includes: the view only calls booking.booking_items.size
    # (item count), which now reads the booking_items_count counter cache instead of
    # preloading every item row for every booking on the page.
    #
    # eager_load (LEFT OUTER JOIN) instead of includes: Rails runs it as one
    # "distinct ids, then full row fetch by those ids" pair of queries covering
    # all five associations at once (it correctly dedupes the has_many
    # booking_invoices rows when building the AR objects), replacing what used
    # to be five separate round trips (bookings + customers + users +
    # franchises + stores + booking_invoices) with two.
    @bookings = @bookings.eager_load(:customer, { user: :franchise }, :store, :booking_invoices)
                         .preload(:sales_receipt)
                         .page(params[:page]).per(@per_page)

    # Kaminari's #total_count issues its own COUNT(*) with the same WHERE we
    # already summed above via the GROUP BY (and only skips it itself when this
    # page comes back short of @per_page). Seed it so a full page doesn't pay
    # for that query a second time; harmless if a future Kaminari drops the ivar
    # (worst case is that one extra query comes back).
    @bookings.instance_variable_set(:@total_count, filtered_total) if @bookings.respond_to?(:total_count)

    # Batch-preload associated_invoice for bookings with no BookingInvoice,
    # replacing up to N individual LIKE queries with a single batched query.
    bookings_without_bi = @bookings.select { |b| b.booking_invoices.empty? }
    if bookings_without_bi.any?
      numbers = bookings_without_bi.map(&:booking_number)
      like_clauses = numbers.map { "invoice_items.description LIKE ?" }.join(" OR ")
      matched = InvoiceItem.joins(:invoice)
                           .eager_load(:invoice)
                           .where(like_clauses, *numbers.map { |n| "%#{n}%" })
      inv_by_number = {}
      matched.each do |item|
        numbers.each { |bn| inv_by_number[bn] ||= item.invoice if item.description.include?(bn) }
      end
      bookings_without_bi.each do |b|
        b.instance_variable_set(:@associated_invoice, inv_by_number[b.booking_number])
      end
    end

    # Paid amounts for the list's Mark as Paid / Partial Payment buttons, in one query.
    @payment_invoices = Invoice.where(invoice_number: @bookings.map(&:invoice_number).compact_blank)
                               .select(:id, :invoice_number, :total_amount, :paid_amount, :payment_status, :paid_at, :share_token)
                               .index_by(&:invoice_number)

    # The customer filter dropdown searches on demand via the search_customers
    # AJAX endpoint now, instead of preloading up to 500 customers (a full extra
    # query plus a large rendered <select>) on every single bookings list view.
    # Only the currently-selected customer, if any, needs to be loaded here so
    # its name shows in the closed dropdown.
    @selected_customer_for_filter = Customer.find_by(id: params[:customer_id]) if params[:customer_id].present?
  end
end
