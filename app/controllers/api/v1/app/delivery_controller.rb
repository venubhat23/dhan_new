# Delivery app — a logged-in delivery person sees and updates ONLY the
# bookings assigned to them (bookings.delivery_person_id), plus a route map.
class Api::V1::App::DeliveryController < Api::V1::App::BaseController
  before_action :require_delivery_person!
  before_action :set_booking, only: [:show, :update_status, :collect_payment, :task, :start_task, :complete_task]

  OPEN = Booking::OPEN_DELIVERY_STATUSES
  # Statuses a delivery person may set.
  ALLOWED = %w[shipped delivered].freeze

  # GET /delivery/bookings?scope=today|pending|delivered|all&date=YYYY-MM-DD
  def index
    scope = my_bookings.includes(:customer, :store)
    case params[:scope].presence || 'pending'
    when 'today' then scope = scope.where(status: OPEN).where(expected_delivery_date: [Date.current, nil])
    when 'pending' then scope = scope.where(status: OPEN)
    when 'delivered' then scope = scope.where(status: 'delivered')
    end
    scope = scope.where(expected_delivery_date: Date.iso8601(params[:date])) if params[:date].present?
    rows, meta = paginate(scope.order(Arel.sql('expected_delivery_date NULLS LAST, expected_delivery_time NULLS LAST, bookings.id')))
    render_success(rows.map { |b| booking_json(b).merge(location: location_json(b)) }, meta: meta)
  rescue Date::Error
    render_error('Invalid date, use YYYY-MM-DD')
  end

  # GET /delivery/bookings/:id
  def show
    render_success(booking_json(@booking, full: true))
  end

  # PATCH /delivery/bookings/:id/status { "status": "delivered" | "shipped", "note": "" }
  def update_status
    status = params[:status].to_s
    return render_error("Status must be one of #{ALLOWED.join(', ')}", :unprocessable_entity) unless ALLOWED.include?(status)

    note = "#{Booking.status_label(status)} by #{current_delivery_person.display_name}" \
           "#{params[:note].present? ? " — #{params[:note]}" : ''} at #{Time.current.strftime('%d/%m/%Y %I:%M %p')}"
    case status
    when 'delivered' then @booking.mark_as_delivered!
    when 'shipped' then @booking.mark_as_shipped!
    else @booking.update!(status: status)
    end
    @booking.update_columns(notes: [@booking.reload.notes.presence, note].compact.join("\n"), delivered_to: params[:delivered_to].presence || @booking.delivered_to)
    render_success(booking_json(@booking.reload), message: "Marked #{Booking.status_label(@booking.status)}")
  end

  # POST /delivery/bookings/:id/collect_payment { "amount": 500, "paid_via": "cash" }
  # Full amount (or no amount) → marks paid; less → partial payment on the invoice.
  def collect_payment
    return render_error('Booking is already paid') if @booking.payment_status_paid?

    error = record_collection(params[:amount].presence&.to_f, params[:paid_via])
    return render_error(error) if error

    @booking_invoice_cache = nil
    render_success(booking_json(@booking.reload), message: 'Payment recorded')
  end

  # GET /delivery/route?date=YYYY-MM-DD&origin_lat=&origin_lng=
  # Today's (or the given day's) open stops in delivery-time order, each with a
  # map link, plus one Google Maps directions URL covering every stop.
  def route
    date = params[:date].present? ? Date.iso8601(params[:date]) : Date.current
    bookings = my_bookings.includes(:customer).where(status: OPEN)
                          .where('expected_delivery_date = ? OR expected_delivery_date IS NULL', date)
                          .order(Arel.sql('expected_delivery_time NULLS LAST, bookings.id')).to_a
    stops = bookings.each_with_index.map do |b, i|
      { stop: i + 1, booking_id: b.id, booking_number: b.booking_number,
        customer_name: b.customer_name.presence || b.customer&.display_name,
        customer_phone: b.customer_phone.presence || b.customer&.mobile,
        expected_delivery_date: b.expected_delivery_date&.iso8601,
        expected_delivery_time: b.expected_delivery_time, expected_delivery_time_label: b.expected_delivery_time_label,
        due_amount: money(b.total_amount.to_f - booking_paid_amount(b)),
        status: b.status, status_label: Booking.status_label(b.status) }.merge(location_json(b))
    end
    points = stops.map { |s| s[:latitude] && s[:longitude] ? "#{s[:latitude]},#{s[:longitude]}" : s[:address] }.compact_blank
    directions = nil
    if points.any?
      dest = points.last
      waypoints = points[0...-1].first(9) # Google Maps URLs accept up to 9 waypoints
      directions = 'https://www.google.com/maps/dir/?api=1&travelmode=driving' \
                   "&destination=#{ERB::Util.url_encode(dest)}"
      directions += "&origin=#{params[:origin_lat]},#{params[:origin_lng]}" if params[:origin_lat].present? && params[:origin_lng].present?
      directions += "&waypoints=#{ERB::Util.url_encode(waypoints.join('|'))}" if waypoints.any?
    end
    render_success({ date: date.iso8601, total_stops: stops.size, directions_url: directions, stops: stops })
  rescue Date::Error
    render_error('Invalid date, use YYYY-MM-DD')
  end

  # ---- /delivery/tasks — the URLs and JSON shape of the old /api/v1/mobile
  # delivery API, which the delivery app still calls. A task is a booking
  # assigned to this delivery person (task id = booking id).

  # GET /delivery/tasks/today — every open booking assigned to this person,
  # whatever its delivery date, so a booking shows as soon as it is assigned.
  def tasks_today
    today = Date.current
    bookings = my_bookings.includes(:customer, :store, booking_items: [:product, :product_variant])
                          .where(status: OPEN)
                          .order(Arel.sql('expected_delivery_date NULLS LAST, expected_delivery_time NULLS LAST, bookings.id')).to_a
    invoices = Invoice.where(invoice_number: bookings.filter_map(&:invoice_number)).index_by(&:invoice_number)
    @booking_invoice_cache = bookings.to_h { |b| [b.id, invoices[b.invoice_number]] }
    completed = my_bookings.where(status: 'delivered', expected_delivery_date: today).count
    tasks = bookings.map { |b| task_json(b) }

    render_success({
      summary: { total_tasks: tasks.size + completed, completed: completed, pending: tasks.size, failed: 0,
                 total_collection: money(tasks.sum { |t| t[:payment][:amount_to_collect] }) },
      tasks: tasks,
      route_optimization: { suggested_sequence: tasks.map { |t| t[:id] } }
    })
  end

  # GET /delivery/tasks/:id
  def task
    render_success({ task: task_json(@booking) })
  end

  # POST /delivery/tasks/:id/start
  def start_task
    return render_error('This booking is already closed', :unprocessable_entity) unless OPEN.include?(@booking.status)

    @booking.mark_as_shipped! unless @booking.shipped?
    render_success({ task_id: @booking.id, status: 'in_progress', started_at: Time.current.iso8601 }, message: 'Delivery started')
  end

  # POST /delivery/tasks/:id/complete
  # { "notes": "", "payment_collected": { "amount": 500, "method": "cash" } }  (both optional)
  def complete_task
    return render_error('This booking is already closed', :unprocessable_entity) unless OPEN.include?(@booking.status)

    payment = params[:payment_collected]
    payment = {} unless payment.respond_to?(:key?)
    if payment[:amount].to_f.positive? && !@booking.payment_status_paid?
      error = record_collection(payment[:amount].to_f, payment[:method] || payment[:paid_via])
      return render_error(error) if error
    end

    deliver!(@booking)
    next_id = my_bookings.where(status: OPEN)
                         .order(Arel.sql('expected_delivery_date NULLS LAST, expected_delivery_time NULLS LAST, bookings.id')).pick(:id)
    render_success({ task_id: @booking.id, status: 'completed', completed_at: Time.current.iso8601,
                     payment_status: @booking.payment_status, next_task_id: next_id },
                   message: 'Delivery completed successfully')
  end

  # POST /delivery/tasks/bulk_complete { "booking_ids": [101, 102], "notes": "" }
  # POST /delivery/bulk_mark_done    { "delivery_ids": [101, 102] }  (old app path; same action)
  # The delivery person always comes from the token, and the time is the server's.
  # Marks many of this person's open bookings delivered. Payment is not touched;
  # one failing booking does not stop the rest.
  def bulk_complete
    ids = Array(params[:booking_ids].presence || params[:delivery_ids]).map(&:to_i).select(&:positive?).uniq
    return render_error('booking_ids (or delivery_ids) is required', :unprocessable_entity) if ids.empty?

    bookings = my_bookings.where(id: ids).index_by(&:id)
    completed = []
    failed = []
    ids.each do |id|
      booking = bookings[id]
      if booking.nil?
        failed << { booking_id: id, message: 'Not assigned to you' }
      elsif OPEN.exclude?(booking.status)
        failed << { booking_id: id, message: 'This booking is already closed' }
      else
        deliver!(booking)
        completed << id
      end
    rescue StandardError => e
      Rails.logger.error("bulk_complete booking #{id}: #{e.class} #{e.message}")
      failed << { booking_id: id, message: e.is_a?(ActiveRecord::RecordInvalid) ? e.message : 'Could not mark as delivered' }
    end
    return render_error('None of the bookings could be marked delivered', :unprocessable_entity, failed) if completed.empty?

    render_success({ delivery_person_id: current_delivery_person.id, completed_count: completed.size,
                     completed_ids: completed, failed: failed },
                   message: "#{completed.size} of #{ids.size} deliveries completed")
  end

  private

  TASK_STATUSES = { 'packed' => 'in_progress', 'shipped' => 'in_progress', 'shop_pickup' => 'in_progress',
                    'delivered' => 'completed', 'cancelled' => 'cancelled', 'returned' => 'returned', 'refund' => 'refund' }.freeze

  def deliver!(booking)
    booking.mark_as_delivered!
    note = "Delivered by #{current_delivery_person.display_name}#{params[:notes].present? ? " — #{params[:notes]}" : ''}"
    booking.update_columns(notes: [booking.reload.notes.presence, note].compact.join("\n"))
  end

  # Records money collected for @booking (nil amount = the full balance).
  # Returns an error message, or nil when recorded.
  def record_collection(amount, paid_via)
    invoice = booking_invoice(@booking) || @booking.generate_quick_invoice!
    due = invoice ? invoice.total_amount.to_f - invoice.paid_amount.to_f : @booking.total_amount.to_f
    amount ||= due
    return 'Please enter a valid amount' if amount <= 0
    return "Amount is more than the balance due (#{money(due)})" if amount > due + 0.01

    if amount >= due - 0.01
      @booking.paid_via = paid_via if Booking::PAID_VIA_OPTIONS.key?(paid_via.to_s)
      @booking.payment_status = :paid
      @booking.save!
    else
      invoice.record_payment!(amount, notes: "Collected by #{current_delivery_person.display_name} (#{paid_via.presence || 'cash'})")
    end
    nil
  end

  def task_json(b)
    place = location_json(b)
    due = money(b.total_amount.to_f - booking_paid_amount(b))
    {
      id: b.id, type: 'order', order_number: b.booking_number, delivery_person_id: b.delivery_person_id,
      customer: { name: b.customer_name.presence || b.customer&.display_name,
                  mobile: b.customer_phone.presence || b.customer&.mobile,
                  address: place[:address], landmark: b.customer&.try(:landmark), pincode: b.customer&.try(:pincode),
                  latitude: place[:latitude], longitude: place[:longitude], maps_url: place[:maps_url] },
      items: b.booking_items.map { |i| line = booking_item_json(i); { product_name: line[:name], quantity: line[:quantity], unit: line[:unit] } },
      payment: { method: b.payment_method, amount_to_collect: due, status: b.payment_status, total_amount: money(b.total_amount) },
      delivery_date: b.expected_delivery_date&.iso8601, delivery_slot: b.expected_delivery_time_label,
      priority: 'normal', status: TASK_STATUSES.fetch(b.status, 'pending'),
      booking_status: b.status, booking_status_label: Booking.status_label(b.status),
      special_instructions: b.notes
    }
  end

  def my_bookings
    Booking.where(delivery_person_id: current_delivery_person.id).where.not(status: 'draft')
  end

  def set_booking
    @booking = my_bookings.includes(:customer, booking_items: [:product, :product_variant]).find(params[:id])
  end
end
