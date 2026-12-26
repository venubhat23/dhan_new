class StoreAdmin::BookingsController < StoreAdmin::ApplicationController
  before_action -> { require_permission!(:can_create_bookings?, message: 'You do not have permission to manage bookings.') },
                only: [:new, :create, :edit, :update, :destroy]
  before_action :set_booking, only: [:show, :edit, :update, :destroy, :generate_invoice, :invoice,
                                     :convert_to_order, :update_status, :cancel, :cancel_order,
                                     :mark_delivered, :mark_completed, :mark_paid, :manage_stage,
                                     :update_stage, :update_delivery_charge, :stage_transition,
                                     :process_stage_transition]

  LIST_STATE_PARAMS = %i[page search status date_from date_to customer_id b2b booked_by payment_status delivery_pending].freeze

  INITIAL_PICKER_LIMIT = 40

  def index
    @bookings = store_bookings.recent

    if params[:search].present?
      term = "%#{params[:search]}%"
      @bookings = @bookings.where('booking_number LIKE ? OR customer_name LIKE ? OR customer_email LIKE ? OR customer_phone LIKE ?', term, term, term, term)
    end
    @bookings = @bookings.where(status: Booking.status_filter_values(params[:status]))                if params[:status].present? && params[:status].strip != ''
    @bookings = @bookings.where(created_at: params[:date_from]..params[:date_to]) if params[:date_from].present? && params[:date_to].present?
    @bookings = @bookings.where(customer_id: params[:customer_id])      if params[:customer_id].present? && params[:customer_id].strip != ''
    @bookings = @bookings.where(is_b2b: true)                           if params[:b2b] == '1'
    @bookings = @bookings.where(payment_status: params[:payment_status]) if params[:payment_status].present? && params[:payment_status].strip != ''
    @bookings = @bookings.where(status: Booking::PENDING_ORDER_STATUSES) if params[:delivery_pending] == '1'

    stats_counts = @bookings.reorder('').group(:status).count
    @booking_stats = {
      draft:      stats_counts['draft'].to_i,
      pending:    stats_counts['ordered_and_delivery_pending'].to_i,
      processing: stats_counts.slice('confirmed', 'processing', 'packed').values.sum,
      shipped:    stats_counts.slice('shipped', 'shop_pickup', 'out_for_delivery').values.sum,
      completed:  stats_counts['completed'].to_i,
      issues:     (stats_counts['cancelled'].to_i + stats_counts['returned'].to_i)
    }
    @bookings_for_stats = @bookings

    @per_page = (SystemSetting.respond_to?(:default_pagination_per_page) ? SystemSetting.default_pagination_per_page : 20)
    @bookings = @bookings.includes(:customer, { user: :franchise }, :store, :booking_invoices).page(params[:page]).per(@per_page)

    # Batch-preload associated_invoice for EVERY booking on the page (not just
    # ones without a BookingInvoice): #invoice_link_path checks
    # associated_invoice *before* booking_invoices, even when a BookingInvoice
    # already exists, so any booking left un-memoized fired its own
    # LIKE-joined query per row (the view calls invoice_link_path for every
    # booking with an invoice). One batched query replaces up to N —
    # mirrors Admin::BookingsController#index.
    page_bookings = @bookings.to_a
    if page_bookings.any?
      numbers = page_bookings.map(&:booking_number)
      like_clauses = numbers.map { "invoice_items.description LIKE ?" }.join(" OR ")
      matched = InvoiceItem.joins(:invoice)
                           .eager_load(:invoice)
                           .where(like_clauses, *numbers.map { |n| "%#{n}%" })
      inv_by_number = {}
      matched.each do |item|
        numbers.each { |bn| inv_by_number[bn] ||= item.invoice if item.description.include?(bn) }
      end
      page_bookings.each do |b|
        b.instance_variable_set(:@associated_invoice, inv_by_number[b.booking_number])
      end
    end

    @summary = calculate_bookings_summary
    # Not cached/capped: a freshly created customer must show up immediately.
    @customers = Customer.select(:id, :full_name, :email, :mobile).order(:full_name).to_a
  end

  STATUS_FILTER_ACTIONS = {
    pending: 'ordered_and_delivery_pending', confirmed: 'confirmed', processing: 'processing',
    packed: 'packed', shipped: 'shipped', out_for_delivery: 'out_for_delivery',
    delivered: 'delivered', completed: 'completed', cancelled: 'cancelled', returned: 'returned'
  }.freeze

  STATUS_FILTER_ACTIONS.each do |action_name, status_value|
    define_method(action_name) do
      params[:status] = status_value
      index
      render :index unless performed?
    end
  end

  def show
    @list_state = list_state_params
    @booking_items = @booking.booking_items.includes(product: [:category, image_attachment: :blob])
    @can_update_status = @booking.store_id == @current_store.id
    @available_statuses = (Booking.statuses.keys - [@booking.status] rescue [])
  end

  def new
    @booking = @current_store.bookings.build
    @booking.booking_items.build
    @preselected_customer = Customer.find_by(id: params[:customer_id]) if params[:customer_id].present?
    if @preselected_customer
      @booking.customer_id = @preselected_customer.id
      @booking.customer_name = @preselected_customer.display_name
      @booking.customer_phone = @preselected_customer.mobile
      contact = Customer.booking_contacts_for([@preselected_customer])[@preselected_customer.id]
      @booking.customer_email = contact[:email]
      @booking.delivery_address = contact[:address]
      if @preselected_customer.is_b2b?
        @booking.is_b2b = true
        @booking.gstin  = @preselected_customer.gst_no
      end
    end
    load_new_form(limit: INITIAL_PICKER_LIMIT)
    render 'admin/bookings/new'
  end

  def create
    @booking = @current_store.bookings.build(booking_params)
    @booking.store_id = @current_store.id
    @booking.user = current_user if @booking.respond_to?(:user=)
    @booking.booked_by = 'store_admin' if @booking.respond_to?(:booked_by=)
    @booking.booking_date = @booking.booking_date.presence || Time.current

    @booking.discount_amount = params.dig(:booking, :discount_amount).to_s.gsub(/\s+/, '').to_f.clamp(0, Float::INFINITY)
    @booking.shipping_charges = params.dig(:booking, :shipping_charges).to_s.gsub(/\s+/, '').to_f.clamp(0, Float::INFINITY) if @booking.respond_to?(:shipping_charges=)
    # Store bookings are over-the-counter sales: always created Paid + Delivered
    # (same rule as Admin::BookingsController#create); the invoice follows as paid.
    @booking.status = :delivered
    @booking.payment_status = :paid

    unless validate_stock_availability(@booking)
      return render_new_with_errors
    end

    if @booking.save
      @booking.calculate_totals if @booking.respond_to?(:calculate_totals)
      @booking.payment_status = :paid
      @booking.save!

      invoice_notice = ''
      begin
        invoice = generate_immediate_invoice_for_booking(@booking)
        invoice_notice = " Invoice ##{invoice.invoice_number} generated." if invoice
      rescue => e
        Rails.logger.error "Immediate invoice failed for booking ##{@booking.id}: #{e.message}"
        invoice_notice = ' Note: invoice generation failed.'
      end

      @booking.convert_to_order! if @booking.payment_status_paid? && params[:create_order] == '1' && @booking.respond_to?(:convert_to_order!)
      redirect_to store_admin_booking_path(@booking), notice: "Booking created successfully!#{invoice_notice}"
    else
      flash.now[:alert] = @booking.errors.full_messages.join(', ')
      render_new_with_errors
    end
  end

  def edit
    @list_state = list_state_params
    @products = products_for_picker
    @customers = Customer.order(:full_name)
    @categories = Category.where(status: true).order(:name)
  end

  def update
    @list_state = list_state_params
    # Apply the submitted changes first so the stock check sees what changed
    # (untouched, already-booked lines are skipped).
    @booking.assign_attributes(booking_params)
    unless validate_stock_availability(@booking, is_update: true)
      @products = products_for_picker
      @customers = Customer.order(:full_name)
      return render(:edit, status: :unprocessable_entity)
    end

    if @booking.save
      redirect_to store_admin_bookings_path(@list_state), notice: 'Booking updated successfully!'
    else
      @products = products_for_picker
      @customers = Customer.order(:full_name)
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    if @booking.respond_to?(:order) && @booking.order.present?
      return redirect_to(store_admin_bookings_path(list_state_params), alert: 'Cannot delete booking with associated order.')
    end
    number = @booking.booking_number
    customer_name = @booking.customer&.display_name || 'Unknown'

    if defined?(Invoice)
      Invoice.joins(:invoice_items).where('invoice_items.description LIKE ?', "%#{number}%").distinct.each do |invoice|
        invoice.invoice_items.where('description LIKE ?', "%#{number}%").destroy_all
        invoice.destroy if invoice.invoice_items.reload.empty?
      end
    end
    @booking.destroy!
    redirect_to store_admin_bookings_path(list_state_params),
                notice: "Booking #{number} for #{customer_name} has been permanently deleted along with all associated records."
  rescue => e
    redirect_to store_admin_bookings_path(list_state_params), alert: "Failed to delete booking: #{e.message}."
  end

  def generate_invoice
    if @booking.invoice_generated?
      return redirect_to(store_admin_booking_path(@booking, list_state_params), notice: 'Invoice already generated.')
    end
    invoice = generate_immediate_invoice_for_booking(@booking)
    if invoice
      redirect_to store_admin_booking_path(@booking, list_state_params), notice: "Invoice ##{invoice.invoice_number} generated successfully."
    else
      @booking.generate_invoice_number
      redirect_to store_admin_booking_path(@booking, list_state_params), notice: 'Invoice generated successfully.'
    end
  end

  def invoice
    respond_to do |format|
      format.html { render template: 'admin/bookings/invoice', layout: 'invoice' }
      format.pdf do
        pdf = WickedPdf.new.pdf_from_string(
          render_to_string('admin/bookings/invoice', formats: [:html], layout: 'invoice_pdf'),
          page_size: 'A4', margin: { top: '0.75in', bottom: '0.75in', left: '0.75in', right: '0.75in' },
          dpi: 300, encoding: 'UTF-8', disable_smart_shrinking: true, print_media_type: true, orientation: 'Portrait'
        )
        send_data pdf, filename: "invoice-#{@booking.invoice_number || @booking.booking_number}-#{Date.current.strftime('%Y%m%d')}.pdf",
                  type: 'application/pdf', disposition: 'attachment'
      end
    end
  end

  def convert_to_order
    if @booking.respond_to?(:order) && @booking.order.present?
      redirect_to store_admin_booking_path(@booking), notice: 'Order already exists for this booking.'
    else
      @booking.convert_to_order!
      redirect_to store_admin_booking_path(@booking), notice: 'Order created successfully!'
    end
  rescue => e
    redirect_to store_admin_booking_path(@booking), alert: "Failed to create order: #{e.message}"
  end

  def update_status
    new_status = params[:new_status] || params[:status]
    if @booking.respond_to?(:next_possible_statuses) && @booking.next_possible_statuses.include?(new_status)
      apply_named_status_transition(new_status)
      message = "Status updated to #{Booking.status_label(new_status)}."
    elsif @booking.update(status: new_status)
      message = "Status updated to #{Booking.status_label(new_status)}."
    else
      return respond_to do |format|
        format.html { redirect_to store_admin_booking_path(@booking, list_state_params), alert: 'Invalid status transition!' }
        format.json { render json: { success: false, error: 'Invalid status transition!' } }
      end
    end
    respond_to do |format|
      format.html do
        target = params[:return_to] == 'index' ? store_admin_bookings_path(list_state_params) : store_admin_booking_path(@booking, list_state_params)
        redirect_to target, notice: message
      end
      format.json { render json: { success: true, message: message, new_status: @booking.status } }
    end
  rescue ActiveRecord::RecordInvalid => e
    alert = "Could not update status: #{e.record.errors.full_messages.to_sentence}"
    respond_to do |format|
      format.html do
        target = params[:return_to] == 'index' ? store_admin_bookings_path(list_state_params) : store_admin_booking_path(@booking, list_state_params)
        redirect_to target, alert: alert
      end
      format.json { render json: { success: false, error: alert }, status: :unprocessable_entity }
    end
  end

  def cancel
    if @booking.update(status: 'cancelled', cancellation_reason: params[:cancellation_reason] || params[:reason])
      redirect_to store_admin_bookings_path, notice: 'Booking cancelled successfully.'
    else
      redirect_to store_admin_booking_path(@booking), alert: 'Failed to cancel booking.'
    end
  end

  def cancel_order
    @booking.cancel_order!(params[:reason])
    redirect_to store_admin_booking_path(@booking, list_state_params), notice: 'Booking cancelled successfully!'
  rescue => e
    redirect_to store_admin_booking_path(@booking, list_state_params), alert: "Failed to cancel: #{e.message}"
  end

  def mark_delivered
    @booking.mark_as_delivered!
    redirect_to store_admin_booking_path(@booking, list_state_params), notice: 'Order marked as delivered!'
  end

  def mark_completed
    @booking.mark_as_completed!
    redirect_to store_admin_booking_path(@booking, list_state_params), notice: 'Order marked as completed!'
  end

  def mark_paid
    if @booking.payment_status_paid?
      return redirect_to(store_admin_booking_path(@booking, list_state_params), notice: 'Booking is already marked as paid.')
    end
    paid_via = params[:paid_via].to_s
    @booking.paid_via = paid_via if Booking::PAID_VIA_OPTIONS.key?(paid_via)
    @booking.payment_status = :paid
    @booking.save!
    flash[:payment_thanks_booking_id] = @booking.id # bookings list offers the WhatsApp thank-you note
    invoice = @booking.invoice_generated? ? Invoice.find_by(invoice_number: @booking.invoice_number) : generate_immediate_invoice_for_booking(@booking)
    notice = invoice ? "Booking marked as paid. Invoice ##{invoice.invoice_number} updated." : 'Booking marked as paid.'
    redirect_to store_admin_booking_path(@booking, list_state_params), notice: notice
  rescue => e
    redirect_to store_admin_booking_path(@booking, list_state_params), alert: "Failed to mark as paid: #{e.message}"
  end

  # Bulk "Mark as Paid" from the bookings list checkboxes; same per-booking
  # effect as mark_paid (Booking#sync_invoice_payment_status syncs the invoice).
  def bulk_mark_paid
    ids = Array(params[:booking_ids]).reject(&:blank?)
    bookings = store_bookings.where(id: ids).where("bookings.payment_status IS NULL OR bookings.payment_status NOT IN ('paid', 'refunded')")

    paid_ids = []
    failures = []
    bookings.find_each do |booking|
      booking.payment_status = :paid
      booking.save!
      paid_ids << booking.id
    rescue => e
      failures << "##{booking.booking_number} (#{e.message})"
    end

    updated = paid_ids.size
    flash[:payment_thanks_booking_id] = paid_ids.first if updated == 1 # single booking: offer the WhatsApp thank-you
    if updated.zero? && failures.empty?
      redirect_to store_admin_bookings_path(list_state_params), alert: 'No unpaid bookings were selected.'
    elsif failures.any?
      redirect_to store_admin_bookings_path(list_state_params),
                  alert: "Marked #{updated} booking(s) as paid. Failed: #{failures.join(', ')}"
    else
      redirect_to store_admin_bookings_path(list_state_params), notice: "Marked #{updated} booking(s) as paid."
    end
  end

  def update_delivery_charge
    new_charge = params[:shipping_charges].to_s.gsub(/\s+/, '').to_f
    new_charge = 0 if new_charge < 0
    @booking.shipping_charges = new_charge
    @booking.calculate_totals! if @booking.respond_to?(:calculate_totals!)
    sync_booking_invoice_totals(@booking)
    respond_to do |format|
      format.html { redirect_to store_admin_booking_path(@booking), notice: 'Delivery charge updated successfully!' }
      format.json { render json: { success: true, shipping_charges: @booking.shipping_charges, total_amount: @booking.total_amount } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to store_admin_booking_path(@booking), alert: "Failed to update delivery charge: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def stage_transition
    @target_stage = params[:target_stage]
    return redirect_to(store_admin_booking_path(@booking), alert: 'Target stage not specified') if @target_stage.blank?
    unless @booking.next_possible_statuses.include?(@target_stage) || (@booking.respond_to?(:can_return?) && @booking.can_return? && @target_stage == 'returned')
      return redirect_to(store_admin_booking_path(@booking), alert: 'Invalid stage transition')
    end
    @delivery_people = DeliveryPerson.where(status: true).order(:first_name, :last_name) if @target_stage == 'shipped' && defined?(DeliveryPerson)
  end

  def process_stage_transition
    @target_stage = params[:target_stage]
    return redirect_to(store_admin_booking_path(@booking), alert: 'Target stage not specified') if @target_stage.blank?

    update_booking_with_transition(build_transition_data)

    case @target_stage
    when 'confirmed'        then process_confirmed_transition
    when 'processing'       then process_processing_transition
    when 'packed'           then process_packed_transition
    when 'shipped'          then process_shipped_transition
    when 'out_for_delivery' then process_out_for_delivery_transition
    when 'delivered'        then process_delivered_transition
    when 'cancelled'        then process_cancelled_transition
    when 'returned'         then process_returned_transition
    else                        process_general_transition
    end
  end

  def manage_stage
    @list_state = list_state_params
    @available_statuses = Booking.status_options
    @next_stages = @booking.next_possible_statuses
  end

  def update_stage
    @list_state = list_state_params
    @target_stage = params[:target_stage] || params.dig(:booking, :status)
    if @target_stage.blank?
      return redirect_to(manage_stage_store_admin_booking_path(@booking, list_state: @list_state), alert: 'Please select a target stage.')
    end
    if update_booking_with_stage_transition(build_stage_transition_data)
      redirect_to store_admin_bookings_path(@list_state), notice: "Booking stage updated to #{Booking.status_label(@target_stage)} successfully."
    else
      redirect_to manage_stage_store_admin_booking_path(@booking, list_state: @list_state),
                  alert: "Failed to update stage: #{@booking.errors.full_messages.join(', ')}"
    end
  rescue => e
    redirect_to manage_stage_store_admin_booking_path(@booking, list_state: @list_state), alert: "Failed to update stage: #{e.message}"
  end

  def realtime_data
    base = store_bookings
    status_counts = base.group(:status).count
    stats = {
      draft: status_counts['draft'].to_i,
      pending: status_counts['ordered_and_delivery_pending'].to_i,
      processing: status_counts.values_at('confirmed', 'processing', 'packed').compact.sum,
      shipped: status_counts.values_at('shipped', 'shop_pickup', 'out_for_delivery').compact.sum,
      delivered: status_counts.values_at('delivered', 'completed').compact.sum,
      issues: status_counts.values_at('cancelled', 'returned').compact.sum,
      total: status_counts.values.sum,
      today_bookings: base.where(created_at: Date.current.all_day).count,
      total_revenue: base.where(status: [:completed, :delivered]).sum(:total_amount),
      last_updated: Time.current.strftime('%I:%M:%S %p')
    }
    recent = base.recent.limit(5).includes(:customer).map do |b|
      { id: b.id, booking_number: b.booking_number,
        customer_name: b.customer&.display_name || b.customer_name,
        status: b.status, status_color: b.try(:status_color), status_icon: b.try(:status_icon),
        total_amount: b.total_amount, created_at: b.created_at.strftime('%d %b %Y %I:%M %p'),
        items_count: b.try(:booking_items_count) || b.booking_items.size }
    end
    render json: { success: true, stats: stats, recent_bookings: recent }
  rescue => e
    render json: { success: false, error: e.message }
  end

  # Same JSON as Admin::BookingsController#search_products, with this store's stock.
  def search_products
    products = products_for_picker(q: params[:q], limit: 10)
    render json: products.map { |p|
      {
        id: p.id,
        text: "#{p.name} - #{p.formatted_selling_price}",
        name: p.name,
        price: p.selling_price,
        stock: p.total_batch_stock,
        stock_status: p.stock_status_enhanced,
        stock_status_text: p.stock_status_text_enhanced,
        out_of_stock: p.out_of_stock?,
        low_stock: p.low_stock?,
        minimum_threshold: p.minimum_stock_threshold,
        image_url: p.main_image ? url_for(p.main_image) : nil
      }
    }
  end

  # AJAX product grid for the New Booking picker (search / category / in-stock).
  def product_picker
    products = products_for_picker(q: params[:q], category_id: params[:category_id],
                                   in_stock_only: params[:in_stock] == '1', limit: 60).to_a
    render partial: 'admin/bookings/product_grid',
           locals: { products: products, store_id: @current_store.id, variant_stock: variant_store_stock_map(products) },
           layout: false
  end

  def search_customers
    q = params[:q].to_s.strip
    customers = Customer.order(:full_name).limit(30)
    if q.present?
      term = "%#{ActiveRecord::Base.sanitize_sql_like(q)}%"
      customers = customers.where('full_name ILIKE ? OR email ILIKE ? OR mobile ILIKE ?', term, term, term)
    end
    contacts = Customer.booking_contacts_for(customers)
    render json: customers.map { |c|
      { id: c.id, text: "#{c.display_name} - #{c.mobile}", name: c.display_name, email: contacts[c.id][:email],
        phone: c.mobile, address: contacts[c.id][:address], is_b2b: c.is_b2b, gst_no: c.gst_no }
    }
  end

  private

  def set_booking
    @booking = store_bookings.find(params[:id])
  rescue ActiveRecord::RecordNotFound
    redirect_to store_admin_bookings_path, alert: 'Booking not found for this store.'
  end

  # Everything the shared New Booking page (admin/bookings/new) needs.
  def load_new_form(limit: nil)
    @from_store = true
    @selected_store = @current_store
    @products = products_for_picker(limit: limit).to_a
    @variant_stock = variant_store_stock_map(@products)
    @categories = Category.where(status: true).order(:name)
  end

  def render_new_with_errors
    load_new_form
    render 'admin/bookings/new', status: :unprocessable_entity
  end

  def apply_named_status_transition(new_status)
    case new_status
    when 'confirmed'        then @booking.mark_as_confirmed!
    when 'processing'       then @booking.mark_as_processing!
    when 'packed'           then @booking.mark_as_packed!
    when 'shipped'          then @booking.mark_as_shipped!(params[:tracking_number])
    when 'out_for_delivery' then @booking.mark_as_out_for_delivery!
    when 'delivered'        then @booking.mark_as_delivered!
    when 'completed'        then @booking.mark_as_completed!
    else                        @booking.update!(status: new_status)
    end
  end

  def list_state_params
    params[:list_state]&.permit(*LIST_STATE_PARAMS)&.to_h || {}
  end

  # Was 7 separate count/sum queries over the whole bookings table on every
  # index load; collapsed to 2 (one grouped count, one combined revenue sum)
  # since each round trip to the dev DB costs ~280ms.
  def calculate_bookings_summary
    base = store_bookings
    status_counts = base.group(:status).count

    today_start = Date.current.beginning_of_day
    month_start = Date.current.beginning_of_month
    today_expr  = Arel.sql("SUM(CASE WHEN created_at >= #{Booking.connection.quote(today_start)} THEN total_amount ELSE 0 END)")
    month_expr  = Arel.sql("SUM(total_amount)")
    today_revenue, month_revenue = base.where(created_at: month_start..)
                                        .where.not(status: ['cancelled', 'returned'])
                                        .pick(today_expr, month_expr) || [0, 0]

    {
      total_bookings: status_counts.values.sum,
      pending_bookings: status_counts.values_at('draft', 'ordered_and_delivery_pending', 'confirmed').compact.sum,
      processing_bookings: status_counts.values_at('processing', 'packed', 'shipped', 'shop_pickup', 'out_for_delivery').compact.sum,
      completed_bookings: status_counts.values_at('delivered', 'completed').compact.sum,
      cancelled_bookings: status_counts.values_at('cancelled', 'returned').compact.sum,
      today_revenue: today_revenue.to_f,
      month_revenue: month_revenue.to_f
    }
  end

  def products_for_picker(q: nil, category_id: nil, in_stock_only: false, limit: nil)
    sid = @current_store.id.to_i

    # `cached_stock` must match Store#available_stock_for — the same figure the
    # store-inventory screen and Product Summary show: a store_inventories row
    # (when the store has one for the product) is the source of truth for that
    # store's on-hand; only when there is no row do we fall back to the store's
    # active batch total. The old raw batch sum over-counted whenever
    # store_inventories had been reconciled to a different number.
    batch_sum = "(SELECT COALESCE(SUM(sb.quantity_remaining), 0) FROM stock_batches sb " \
                "WHERE sb.product_id = products.id AND sb.status = 'active' " \
                "AND sb.quantity_remaining > 0 AND sb.store_id = #{sid})"
    inv_sum   = "(SELECT SUM(si.quantity) FROM store_inventories si " \
                "WHERE si.product_id = products.id AND si.store_id = #{sid})"
    effective = "COALESCE(#{inv_sum}, #{batch_sum})"

    scope = Product.active
                   .includes(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)
                   .select("products.*, #{effective} AS cached_stock")
                   .order(Arel.sql("CASE WHEN #{effective} > 0 THEN 0 ELSE 1 END ASC, products.name ASC"))
    # Every typed word must appear in the name (or SKU), in any order.
    q.to_s.split.each do |word|
      term = "%#{ActiveRecord::Base.sanitize_sql_like(word)}%"
      scope = scope.where('products.name ILIKE ? OR products.sku ILIKE ?', term, term)
    end
    scope = scope.where(category_id: category_id) if category_id.present?
    scope = scope.where("#{effective} > 0") if in_stock_only
    limit ? scope.limit(limit) : scope
  end

  # Per-variant on-hand for THIS store, for every variant product on the
  # picker grid, in 2 queries total — mirrors
  # Admin::BookingsController#variant_store_stock_map. The view used to read
  # variant.available_stock directly (the CENTRAL column) for the "Max"
  # quantity and the variant dropdown, which could show far more than this
  # store actually has (and let a store admin key in a quantity the store
  # doesn't have — see validate_stock_availability below, which has the same
  # fix for the actual booking-save check).
  def variant_store_stock_map(products)
    variant_ids = products.flat_map { |p| p.has_multiple_quantities? ? p.product_variants.map(&:id) : [] }
    return {} if variant_ids.empty?

    sid = @current_store.id
    inv_by_variant = StoreInventory.where(store_id: sid, product_variant_id: variant_ids)
                                    .pluck(:product_variant_id, :quantity).to_h
    batch_by_variant = StockBatch.where(store_id: sid, status: 'active', product_variant_id: variant_ids)
                                  .group(:product_variant_id).sum(:quantity_remaining)

    variant_ids.index_with do |vid|
      inv_by_variant.key?(vid) ? inv_by_variant[vid].to_f : batch_by_variant[vid].to_f
    end
  end

  def sync_booking_invoice_totals(booking)
    booking.booking_invoices.each do |bi|
      bi.update!(subtotal: booking.subtotal, tax_amount: booking.tax_amount,
                 discount_amount: booking.discount_amount, total_amount: booking.total_amount)
    end
  end

  def generate_immediate_invoice_for_booking(booking)
    booking.generate_quick_invoice! if booking.respond_to?(:generate_quick_invoice!)
  end

  # "Onion - 1 kg" for a variant line, plain product name otherwise — so the
  # stock error names exactly which line is short.
  def stock_error_name(e)
    variant = e[:item].product_variant if e[:item].product_variant_id.present?
    variant ? "#{e[:product].name} - #{variant.label}" : e[:product].name
  end

  # Stock-error wording. `in_stock` is what's actually on the shelf (matches
  # Product Summary); `held` is what this booking line already holds. When a
  # booked line is being increased, say so instead of reporting
  # in_stock + held as "available", which read like a wrong stock figure.
  def stock_error_message(e)
    in_stock = stock_qty(e[:available].to_f - e[:held].to_f)
    if e[:held].to_f > 0
      "#{stock_error_name(e)}: only #{in_stock} in stock — can't increase from #{stock_qty(e[:held])} to #{stock_qty(e[:requested])} (max #{stock_qty(e[:available])})"
    else
      "#{stock_error_name(e)}: only #{in_stock} in stock, but #{stock_qty(e[:requested])} requested"
    end
  end

  def stock_qty(n)
    helpers.number_with_precision(n.to_f, precision: 2, strip_insignificant_zeros: true)
  end

  def validate_stock_availability(booking, is_update: false)
    active_items = booking.booking_items.reject(&:marked_for_destruction?).select { |i| i.product_id.present? && i.quantity.to_f > 0 }
    return true if active_items.empty?

    products_by_id = Product.where(id: active_items.map(&:product_id).uniq).index_by(&:id)
    variants_by_id = ProductVariant.where(id: active_items.map(&:product_variant_id).compact.uniq).index_by(&:id)
    scope_store_id = booking.store_id || @current_store.id
    stock_errors = []

    store = Store.find_by(id: scope_store_id)

    active_items.each do |item|
      product = products_by_id[item.product_id]
      next unless product
      # Editing a booking must not re-validate lines that are already booked
      # and untouched — their stock was deducted when they were saved, so the
      # "available" figure no longer includes them (e.g. Onion at 0 left would
      # block saving a payment/status change). Only new lines, quantity
      # changes, and product/variant swaps need a stock check.
      next if is_update && item.persisted? &&
              !item.quantity_changed? && !item.product_id_changed? && !item.product_variant_id_changed?
      if product.has_multiple_quantities? && item.product_variant_id.present?
        variant = variants_by_id[item.product_variant_id]
        # Same overlay as products_for_picker / Store#available_stock_for:
        # store_inventories row wins, batch sum is only the fallback. Was
        # variant.available_stock (the CENTRAL column) unconditionally,
        # which could pass this check for far more than the store actually
        # has on hand for that variant.
        available = if store && variant
                      store.available_stock_for(product.id, variant.id).to_f
                    else
                      variant&.available_stock.to_f
                    end
      else
        # Same overlay as products_for_picker / Store#available_stock_for:
        # store_inventories row wins, batch sum is only the fallback.
        available = if store
                      store.available_stock_for(product.id).to_f
                    else
                      StockBatch.available_for_product(product.id, store_id: scope_store_id).sum(:quantity_remaining).to_f
                    end
      end
      held = is_update && item.persisted? && item.quantity_changed? && !item.product_id_changed? && !item.product_variant_id_changed? ? (item.quantity_was || 0).to_f : 0
      available += held
      stock_errors << { product: product, requested: item.quantity, available: available, held: held, item: item } if item.quantity > available
    end

    return true if stock_errors.empty?

    stock_errors.each do |e|
      booking.errors.add(:base, stock_error_message(e))
      e[:item].errors.add(:quantity, stock_error_message(e))
    end
    flash.now[:alert] = "Out of stock: #{stock_errors.map { |e| stock_error_message(e) }.join('; ')}"
    false
  end

  # ---- stage transition data builders (ported verbatim) ------------------

  def build_transition_data
    data = { from_stage: @booking.status, to_stage: @target_stage, timestamp: Time.current,
             user_id: current_user.id, user_name: current_user.try(:full_name) || current_user.email }
    case @target_stage
    when 'shipped'
      data.merge!(courier_service: params[:courier_service], tracking_number: params[:tracking_number],
                  shipping_charges: params[:shipping_charges], expected_delivery_date: params[:expected_delivery_date])
    when 'processing'
      data.merge!(processing_team: params[:processing_team], expected_completion_time: params[:expected_completion_time],
                  estimated_processing_time: params[:estimated_processing_time])
    when 'packed'
      data.merge!(package_weight: params[:package_weight], package_dimensions: params[:package_dimensions], quality_status: params[:quality_status])
    when 'delivered'
      data.merge!(delivery_person: params[:delivery_person], delivery_contact: params[:delivery_contact],
                  delivered_to: params[:delivered_to], delivery_time: params[:delivery_time],
                  customer_satisfaction: params[:customer_satisfaction])
    when 'cancelled'
      data[:cancellation_reason] = params[:cancellation_reason]
    when 'returned'
      data.merge!(return_reason: params[:return_reason], return_condition: params[:return_condition],
                  refund_amount: params[:refund_amount], refund_method: params[:refund_method])
    end
    data[:transition_notes] = params[:transition_notes] if params[:transition_notes].present?
    data
  end

  def update_booking_with_transition(transition_data)
    history = (@booking.stage_history.present? ? JSON.parse(@booking.stage_history) : []) rescue []
    history << transition_data
    attrs = { status: @target_stage, stage_history: history.to_json, stage_updated_at: Time.current,
              stage_updated_by: current_user.id, transition_notes: transition_data[:transition_notes] }
    %i[courier_service tracking_number shipping_charges expected_delivery_date processing_team
       expected_completion_time estimated_processing_time package_weight package_dimensions quality_status
       delivery_person delivery_contact delivered_to delivery_time customer_satisfaction
       cancellation_reason return_reason return_condition refund_amount refund_method].each do |field|
      attrs[field] = params[field] if params[field].present? && @booking.respond_to?("#{field}=")
    end
    @booking.update!(attrs.select { |k, _| @booking.respond_to?("#{k}=") })
  end

  def build_stage_transition_data
    data = { from_stage: @booking.status, to_stage: @target_stage, timestamp: Time.current,
             user_id: current_user.id, user_name: current_user.try(:full_name) || current_user.email }
    case @target_stage
    when 'shipped'
      data.merge!(courier_service: params[:courier_service], tracking_number: params[:tracking_number],
                  shipping_charges: params[:shipping_charges], expected_delivery_date: params[:expected_delivery_date])
    when 'out_for_delivery'
      data.merge!(delivery_person_id: params[:delivery_person_id], delivery_person: params[:delivery_person], delivery_contact: params[:delivery_contact])
    when 'delivered'
      data.merge!(delivery_person: params[:delivery_person], delivery_time: params[:delivery_time], customer_satisfaction: params[:customer_satisfaction])
    when 'cancelled'
      data.merge!(cancellation_reason: params[:cancellation_reason], refund_amount: params[:refund_amount])
    when 'returned'
      data.merge!(return_reason: params[:return_reason], refund_amount: params[:refund_amount])
    end
    data[:notes] = params[:transition_notes] if params[:transition_notes].present?
    data
  end

  def update_booking_with_stage_transition(transition_data)
    @booking.status = @target_stage
    %i[courier_service tracking_number shipping_charges expected_delivery_date delivery_time
       customer_satisfaction delivery_person delivered_to cancellation_reason refund_amount
       return_reason return_condition processing_team estimated_processing_time package_weight
       package_dimensions quality_status delivery_contact delivery_person_id].each do |field|
      val = transition_data[field]
      @booking.public_send("#{field}=", val) if val.present? && @booking.respond_to?("#{field}=")
    end
    history = (@booking.stage_history.present? ? JSON.parse(@booking.stage_history) : []) rescue []
    history << transition_data.stringify_keys
    @booking.stage_history = history.to_json
    @booking.stage_updated_at = Time.current
    @booking.stage_updated_by = current_user.id
    if transition_data[:notes].present? && @booking.respond_to?(:transition_notes)
      @booking.transition_notes = [@booking.transition_notes, transition_data[:notes]].compact.join("\n---\n")
    end
    @booking.save!
  end

  def process_confirmed_transition  = stage_redirect('Booking confirmed successfully!')
  def process_processing_transition = stage_redirect('Booking moved to processing!')
  def process_packed_transition     = stage_redirect('Booking marked as packed!')

  def process_shipped_transition
    if params[:courier_service].blank? || params[:tracking_number].blank?
      return stage_redirect('Courier service and tracking number are required for shipping', alert: true)
    end
    stage_redirect('Booking marked as shipped with tracking details!')
  end

  def process_out_for_delivery_transition
    if params[:delivery_person_id].blank?
      return stage_redirect('Please select a delivery person for out for delivery', alert: true, to: manage_stage_store_admin_booking_path(@booking))
    end
    stage_redirect('Booking marked as out for delivery with delivery person assigned!')
  end

  def process_delivered_transition
    @booking.update!(status: :completed)
    stage_redirect('Booking marked as delivered and completed!')
  end

  def process_cancelled_transition
    return stage_redirect('Cancellation reason is required', alert: true) if params[:cancellation_reason].blank?
    stage_redirect('Booking cancelled successfully!')
  end

  def process_returned_transition
    return stage_redirect('Return reason is required', alert: true) if params[:return_reason].blank?
    stage_redirect('Return processed successfully!')
  end

  def process_general_transition = stage_redirect("Booking updated to #{Booking.status_label(@target_stage)}!")

  def stage_redirect(message, alert: false, to: nil)
    target = to || store_admin_bookings_path
    respond_to do |format|
      format.html { redirect_to target, (alert ? { alert: message } : { notice: message }) }
      format.json { render json: { success: !alert, message: message, status: @booking.status } }
    end
  end

  def booking_params
    params.require(:booking).permit(
      :customer_id, :customer_name, :customer_email, :customer_phone,
      :payment_method, :payment_status, :discount_amount, :shipping_charges, :notes,
      :delivery_address, :cash_received, :change_amount, :status, :store_id,
      :booking_date, :expected_delivery_date, :is_b2b, :gstin,
      booking_items_attributes: [:id, :product_id, :product_variant_id, :quantity, :price, :discount_type, :discount_value, :_destroy]
    )
  end
end
