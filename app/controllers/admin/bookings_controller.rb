class Admin::BookingsController < Admin::ApplicationController
  before_action :authenticate_user!
  before_action :set_booking, only: [:show, :edit, :update, :destroy, :generate_invoice, :invoice, :convert_to_order, :update_status, :cancel_order, :mark_delivered, :mark_completed, :mark_paid, :partial_payment, :manage_stage, :update_stage, :update_delivery_charge, :update_delivery_date, :assign_delivery_person]

  LIST_STATE_PARAMS = %i[page search status date_from date_to customer_id b2b booked_by payment_status delivery_pending pay_sort].freeze
  INITIAL_PICKER_LIMIT = 40

  def index
    # Base scope for filters — no includes here (stats use SQL aggregates, not loaded records)
    base_scope = current_user.franchise? ? Booking.where(user_id: current_user.id) : Booking.all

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

    # FP = paid bookings sink to the bottom (unpaid first); FUP = unpaid sink
    # (paid first). Within each group the usual newest-first order is kept.
    if %w[fp fup].include?(params[:pay_sort])
      paid_rank = params[:pay_sort] == 'fp' ? "CASE WHEN bookings.payment_status = 'paid' THEN 1 ELSE 0 END" :
                                              "CASE WHEN bookings.payment_status = 'paid' THEN 0 ELSE 1 END"
      @bookings = @bookings.reorder(Arel.sql(paid_rank), Arel.sql('bookings.created_at DESC'))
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

  # Status-filtered index views. The routes (collection GETs in config/routes.rb)
  # existed without actions, so links like `completed_admin_bookings_path` raised
  # AbstractController::ActionNotFound. Each action just pre-sets the status
  # filter and reuses #index.
  STATUS_FILTER_ACTIONS = {
    pending:          'ordered_and_delivery_pending',
    confirmed:        'confirmed',
    processing:       'processing',
    packed:           'packed',
    shipped:          'shipped',
    out_for_delivery: 'out_for_delivery',
    delivered:        'delivered',
    completed:        'completed',
    cancelled:        'cancelled',
    returned:         'returned'
  }.freeze

  STATUS_FILTER_ACTIONS.each do |action_name, status_value|
    define_method(action_name) do
      params[:status] = status_value
      index
      render :index unless performed?
    end
  end

  # Landing screen for the "New Store Booking" flow: pick a store, then drop into
  # #new pre-scoped to that store (product picker + stock deduction both run
  # against that store's inventory only).
  # Pure landing/picker screen (no editing happens here), so both queries are
  # cached process-locally for a couple of minutes — see FastCache. Each round
  # trip to the DB costs ~250-300ms on this host, so caching drops a repeat
  # view of this page from ~2 queries / ~500ms to 0 queries.
  def store_booking
    data = FastCache.fetch('admin:store_booking:overview', expires_in: 2.minutes) do
      stores = Store.active.by_display_order.to_a

      # One grouped query for each store's on-hand summary from active batches.
      rows = StockBatch.active
                       .where(store_id: stores.map(&:id))
                       .group(:store_id)
                       .pluck(Arel.sql('store_id, COUNT(DISTINCT product_id), COALESCE(SUM(quantity_remaining), 0)'))
      store_stock = rows.each_with_object({}) do |(sid, products, units), h|
        h[sid] = { products: products.to_i, units: units.to_f }
      end

      { stores: stores, store_stock: store_stock }
    end

    @stores      = data[:stores]
    @store_stock = data[:store_stock]
  end

  def new
    @booking = Booking.new
    @booking.booking_items.build
    @from_store = params[:from_store].present? || params[:store_id].present?

    # Pre-select customer if redirected from quick customer creation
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

    # When a store is chosen, the sale draws down that store's stock — so the
    # product picker must show that store's on-hand, exactly like a store-side
    # booking. Otherwise show central/main inventory (store_id IS NULL) so
    # transferred stock is not double-counted.
    @selected_store = Store.active.find_by(id: params[:store_id]) if params[:store_id].present?
    @booking.store_id = @selected_store.id if @selected_store

    # Only render an initial batch of cards (was: all 200+ active products on
    # every page load — the actual cause of this page being slow, not a query
    # problem). Search/category/in-stock filtering fetches more via AJAX
    # (#product_picker) instead of filtering an already-rendered DOM.
    #
    # `.to_a` here: the partial calls `products&.any?` before iterating it, and
    # `.any?` on an unloaded relation runs its own `SELECT 1 ... LIMIT 1` query
    # separate from the one that loads the records — materializing the array up
    # front makes `.any?` free and drops that extra round trip.
    @products = products_for_picker(@selected_store&.id, limit: INITIAL_PICKER_LIMIT).to_a
    @variant_stock = variant_store_stock_map(@products, @selected_store&.id)

    @categories = Category.where(status: true).order(:name)
    # The "Search & Select Customer" box searches live via #search_customers
    # (AJAX) instead of a preloaded, capped list — that used to load only the
    # first 500 customers and then show just the first 10 matches client-side,
    # so a customer past #500 (or a match beyond the 10 shown) was simply
    # unreachable no matter what was typed.
  end

  def create
    @booking = Booking.new(booking_params)
    @booking.user = current_user

    # Auto-set franchise_id for franchise users
    if current_user.franchise?
      @booking.franchise_id = current_user.franchise&.id
      @booking.booked_by = 'franchise'
    elsif @booking.store_id.present?
      # Store selected on the form: the sale deducts from that store's inventory
      # only, so tag it as a store booking.
      @booking.booked_by = 'store'
    else
      @booking.booked_by = 'admin'
    end

    # Only set booking_date to current time if not provided in params
    @booking.booking_date = @booking.booking_date.present? ? @booking.booking_date : Time.current

    # Clean and validate discount amount
    discount_value = params[:booking][:discount_amount] if params[:booking]
    Rails.logger.info "Processing discount value: #{discount_value.inspect}"

    if discount_value.present?
      # Clean the discount value - remove all whitespace, newlines, etc.
      cleaned_discount = discount_value.to_s.gsub(/\s+/, '').strip
      discount_amount = cleaned_discount.to_f
      @booking.discount_amount = discount_amount > 0 ? discount_amount : 0
      Rails.logger.info "Applied discount: #{@booking.discount_amount}"
    else
      @booking.discount_amount = 0
    end

    # Clean and validate delivery/shipping charge
    shipping_value = params[:booking][:shipping_charges] if params[:booking]

    if shipping_value.present?
      cleaned_shipping = shipping_value.to_s.gsub(/\s+/, '').strip
      shipping_charges = cleaned_shipping.to_f
      @booking.shipping_charges = shipping_charges > 0 ? shipping_charges : 0
      Rails.logger.info "Applied delivery charge: #{@booking.shipping_charges}"
    else
      @booking.shipping_charges = 0
    end

    # Store payment status value for after save (to avoid enum conflicts during validation)
    @payment_status_from_form = params[:booking][:payment_status]
    Rails.logger.info "Payment status from form: #{@payment_status_from_form}"

    # Store bookings are over-the-counter sales: always created Paid + Delivered,
    # whatever the form sent.
    if @booking.store_booking?
      @booking.status = :delivered
      @booking.payment_status = :paid
      @payment_status_from_form = 'paid'
    end

    # Validate stock availability before saving
    unless validate_stock_availability(@booking)
      @selected_store = Store.active.find_by(id: @booking.store_id) if @booking.store_id.present?
      @from_store = @booking.store_id.present?
      @products = products_for_picker(@booking.store_id).to_a
      @variant_stock = variant_store_stock_map(@products, @booking.store_id)
      @categories = Category.where(status: true).order(:name)
      @stores = Store.where(status: true)
      render :new, status: :unprocessable_entity
      return
    end

    if @booking.save
      # Calculate totals after saving
      @booking.calculate_totals

      # Set payment status after initial save (to avoid enum conflicts)
      if @payment_status_from_form == 'paid'
        @booking.payment_status = :paid
      elsif @payment_status_from_form == 'partially_paid'
        @booking.payment_status = :partially_paid
      else
        @booking.payment_status = :unpaid
      end

      # Save again to persist the calculated totals and payment status
      @booking.save!

      # Log the calculated totals for debugging
      Rails.logger.info "Booking totals - Subtotal: #{@booking.subtotal}, Tax: #{@booking.tax_amount}, Discount: #{@booking.discount_amount}, Total: #{@booking.total_amount}"
      Rails.logger.info "Final payment status after save: #{@booking.payment_status}"

      # Generate the invoice immediately, regardless of payment status —
      # the invoice's own payment_status mirrors the booking's (paid vs unpaid).
      invoice_notice = ""
      begin
        invoice = generate_immediate_invoice_for_booking(@booking)
        if invoice
          invoice_notice = " Invoice ##{invoice.invoice_number} generated (#{@booking.payment_status_paid? ? 'paid' : 'unpaid'})."
        end
      rescue => e
        Rails.logger.error "Failed to generate immediate invoice for booking ##{@booking.id}: #{e.message}"
        invoice_notice = " Note: Invoice generation failed."
      end

      # Convert to order if payment is received
      if @booking.payment_status_paid? && params[:create_order] == '1' && @booking.respond_to?(:convert_to_order!)
        @booking.convert_to_order!
      end

      redirect_to admin_booking_path(@booking), notice: "Booking created successfully!#{invoice_notice}"
    else
      Rails.logger.error "Booking creation failed: #{@booking.errors.full_messages.join(', ')}"
      Rails.logger.error "Booking items errors: #{@booking.booking_items.map(&:errors).map(&:full_messages).flatten.join(', ')}"

      @selected_store = Store.active.find_by(id: @booking.store_id) if @booking.store_id.present?
      @from_store = @booking.store_id.present?
      @products = products_for_picker(@booking.store_id).to_a
      @variant_stock = variant_store_stock_map(@products, @booking.store_id)
      @categories = Category.where(status: true).order(:name)
      @stores = Store.where(status: true)
      flash.now[:alert] = @booking.errors.full_messages.join(', ')
      render :new, status: :unprocessable_entity
    end
  end

  def show
    @list_state = list_state_params
    @booking_items = @booking.booking_items.includes(product: [:category, image_attachment: :blob, additional_images_attachments: :blob])
  end

  def edit
    @list_state = list_state_params
    @products = Product.active.includes(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)
    @customers = Customer.all.order(:full_name)
  end

  def update
    @list_state = list_state_params

    # Apply the submitted changes first so the stock check sees what actually
    # changed (it used to run against the saved rows, re-checking untouched
    # lines whose stock is already deducted, and never seeing real edits).
    @booking.assign_attributes(booking_params)

    unless validate_stock_availability(@booking, is_update: true)
      @products = Product.active.includes(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)
      @customers = Customer.all.order(:full_name)
      render :edit, status: :unprocessable_entity
      return
    end

    if @booking.save
      redirect_to admin_bookings_path(@list_state), notice: 'Booking updated successfully!'
    else
      @products = Product.active.includes(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)
      @customers = Customer.all.order(:full_name)
      render :edit
    end
  end

  def destroy
    begin
      # Check for associated orders (if enabled)
      if @booking.respond_to?(:order) && @booking.order.present?
        redirect_to admin_bookings_path(list_state_params), alert: 'Cannot delete booking with associated order.'
        return
      end

      # Store booking info for confirmation message
      booking_number = @booking.booking_number
      customer_name = @booking.customer&.display_name || 'Unknown'

      # Log the deletion for audit purposes
      Rails.logger.info "Deleting booking #{booking_number} (ID: #{@booking.id}) for customer #{customer_name} by user #{current_user&.email || 'Unknown'}"

      # Also clean up any regular Invoice records that might reference this booking
      if defined?(Invoice)
        related_invoices = Invoice.where("invoice_items.description LIKE ?", "%#{booking_number}%")
                                  .joins(:invoice_items)
        if related_invoices.any?
          Rails.logger.info "Found #{related_invoices.count} invoice(s) with items referencing booking #{booking_number}"
          related_invoices.each do |invoice|
            # Only delete invoice items that reference this booking
            invoice.invoice_items.where("description LIKE ?", "%#{booking_number}%").destroy_all
            # Delete the entire invoice if it has no items left
            if invoice.invoice_items.count == 0
              Rails.logger.info "Deleting empty invoice #{invoice.invoice_number} after removing booking items"
              invoice.destroy
            end
          end
        end
      end

      # Delete the booking (will cascade delete all associated records due to dependent: :destroy)
      @booking.destroy!

      # Log successful deletion
      Rails.logger.info "Successfully deleted booking #{booking_number} and all associated records"

      redirect_to admin_bookings_path(list_state_params), notice: "Booking #{booking_number} for #{customer_name} has been permanently deleted along with all associated records."
    rescue => e
      # Log the error
      Rails.logger.error "Failed to delete booking #{@booking.booking_number} (ID: #{@booking.id}): #{e.message}"
      Rails.logger.error e.backtrace.join("\n")

      # Provide user-friendly error message
      redirect_to admin_bookings_path(list_state_params), alert: "Failed to delete booking: #{e.message}. Please try again or contact support if the issue persists."
    end
  end

  def generate_invoice
    if @booking.invoice_generated?
      redirect_to admin_booking_path(@booking, list_state_params), notice: 'Invoice already generated.'
      return
    end

    invoice = generate_immediate_invoice_for_booking(@booking)
    if invoice
      redirect_to admin_booking_path(@booking, list_state_params), notice: "Invoice ##{invoice.invoice_number} generated successfully."
    else
      @booking.generate_invoice_number
      redirect_to admin_booking_path(@booking, list_state_params), notice: 'Invoice generated successfully.'
    end
  end

  def invoice
    respond_to do |format|
      format.html { render template: 'admin/bookings/invoice', layout: 'invoice' }
      format.pdf do
        pdf = WickedPdf.new.pdf_from_string(
          render_to_string('admin/bookings/invoice', formats: [:html], layout: 'invoice_pdf'),
          page_size: 'A4',
          margin: {
            top: '0.75in',
            bottom: '0.75in',
            left: '0.75in',
            right: '0.75in'
          },
          dpi: 300,
          encoding: 'UTF-8',
          disable_smart_shrinking: true,
          print_media_type: true,
          orientation: 'Portrait',
          header: {
            html: {
              template: 'shared/pdf_header'
            }
          },
          footer: {
            html: {
              template: 'shared/pdf_footer'
            }
          }
        )

        invoice_filename = "invoice-#{@booking.invoice_number || @booking.booking_number}-#{Date.current.strftime('%Y%m%d')}.pdf"

        send_data pdf,
                  filename: invoice_filename,
                  type: 'application/pdf',
                  disposition: 'attachment'
      end
    end
  end

  def convert_to_order
    if @booking.order.present?
      redirect_to admin_order_path(@booking.order), notice: 'Order already exists for this booking.'
    else
      order = @booking.convert_to_order!
      redirect_to admin_order_path(order), notice: 'Order created successfully!'
    end
  end

  # Status management actions
  def update_status
    new_status = params[:status]

    if @booking.next_possible_statuses.include?(new_status)
      case new_status
      when 'ordered_and_delivery_pending'
        @booking.update!(status: :ordered_and_delivery_pending)
        message = 'Booking moved to Ordered & Delivery Pending!'
      when 'confirmed'
        @booking.mark_as_confirmed!
        message = 'Booking confirmed successfully!'
      when 'processing'
        @booking.mark_as_processing!
        message = 'Order marked as processing!'
      when 'packed'
        @booking.mark_as_packed!
        message = 'Order packed successfully!'
      when 'shipped'
        @booking.mark_as_shipped!(params[:tracking_number])
        message = 'Order shipped successfully!'
      when 'out_for_delivery'
        @booking.mark_as_out_for_delivery!
        message = 'Order is out for delivery!'
      when 'delivered'
        @booking.mark_as_delivered!
        message = 'Order delivered and completed successfully!'
      when 'completed'
        @booking.mark_as_completed!
        message = 'Order completed!'
      else
        @booking.update!(status: new_status)
        message = "Status updated to #{Booking.status_label(new_status)}!"
      end

      respond_to do |format|
        format.html {
          if params[:return_to] == 'index'
            redirect_to admin_bookings_path(list_state_params), notice: message
          else
            redirect_to admin_booking_path(@booking, list_state_params), notice: message
          end
        }
        format.json { render json: { success: true, message: message, new_status: @booking.status } }
      end
    else
      respond_to do |format|
        format.html {
          if params[:return_to] == 'index'
            redirect_to admin_bookings_path(list_state_params), alert: 'Invalid status transition!'
          else
            redirect_to admin_booking_path(@booking, list_state_params), alert: 'Invalid status transition!'
          end
        }
        format.json { render json: { success: false, error: 'Invalid status transition!' } }
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    alert = "Could not update status: #{e.record.errors.full_messages.to_sentence}"
    respond_to do |format|
      format.html {
        if params[:return_to] == 'index'
          redirect_to admin_bookings_path(list_state_params), alert: alert
        else
          redirect_to admin_booking_path(@booking, list_state_params), alert: alert
        end
      }
      format.json { render json: { success: false, error: alert }, status: :unprocessable_entity }
    end
  end

  def cancel_order
    reason = params[:reason]
    @booking.cancel_order!(reason)
    redirect_to admin_booking_path(@booking, list_state_params), notice: 'Booking cancelled successfully!'
  end

  def mark_delivered
    @booking.mark_as_delivered!
    redirect_to admin_booking_path(@booking, list_state_params), notice: 'Order marked as delivered!'
  end

  def mark_completed
    @booking.mark_as_completed!
    redirect_to admin_booking_path(@booking, list_state_params), notice: 'Order marked as completed!'
  end

  # Redirects back to wherever it was triggered from (booking page or the list).
  def mark_paid
    if @booking.payment_status_paid?
      redirect_back fallback_location: admin_booking_path(@booking, list_state_params), notice: 'Booking is already marked as paid.'
      return
    end

    paid_via = params[:paid_via].to_s
    @booking.paid_via = paid_via if Booking::PAID_VIA_OPTIONS.key?(paid_via)
    @booking.payment_status = :paid
    @booking.save! # syncs the existing invoice to fully_paid via the payment_status callback, if one exists
    flash[:payment_thanks_booking_id] = @booking.id # bookings list offers the WhatsApp thank-you note

    invoice = @booking.invoice_generated? ? Invoice.find_by(invoice_number: @booking.invoice_number) : generate_immediate_invoice_for_booking(@booking)
    if invoice
      redirect_back fallback_location: admin_booking_path(@booking, list_state_params), notice: "Booking marked as paid. Invoice ##{invoice.invoice_number} updated."
    else
      redirect_back fallback_location: admin_booking_path(@booking, list_state_params), notice: 'Booking marked as paid.'
    end
  rescue => e
    redirect_back fallback_location: admin_booking_path(@booking, list_state_params), alert: "Failed to mark as paid: #{e.message}"
  end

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

  # Bulk "Mark as Paid" from the bookings list checkboxes. Same per-booking
  # effect as mark_paid: saving payment_status=paid syncs (or generates) the
  # booking's invoice via Booking#sync_invoice_payment_status.
  def bulk_mark_paid
    ids = Array(params[:booking_ids]).reject(&:blank?)
    scope = current_user.franchise? ? Booking.where(user_id: current_user.id) : Booking.all
    bookings = scope.where(id: ids).where("bookings.payment_status IS NULL OR bookings.payment_status NOT IN ('paid', 'refunded')")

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
      redirect_to admin_bookings_path(list_state_params), alert: 'No unpaid bookings were selected.'
    elsif failures.any?
      redirect_to admin_bookings_path(list_state_params),
                  alert: "Marked #{updated} booking(s) as paid. Failed: #{failures.join(', ')}"
    else
      redirect_to admin_bookings_path(list_state_params), notice: "Marked #{updated} booking(s) as paid."
    end
  end

  # Bulk "Mark as Delivered" from the same checkboxes. Same per-booking effect as
  # mark_delivered; delivered/cancelled/returned/refunded ones are skipped.
  def bulk_mark_delivered
    ids = Array(params[:booking_ids]).reject(&:blank?)
    scope = current_user.franchise? ? Booking.where(user_id: current_user.id) : Booking.all

    updated = 0
    failures = []
    scope.where(id: ids).find_each do |booking|
      next unless booking.can_mark_delivered?

      booking.mark_as_delivered!
      updated += 1
    rescue => e
      failures << "##{booking.booking_number} (#{e.message})"
    end

    if failures.any?
      redirect_to admin_bookings_path(list_state_params),
                  alert: "Marked #{updated} booking(s) as delivered. Failed: #{failures.join(', ')}"
    elsif updated.zero?
      redirect_to admin_bookings_path(list_state_params), alert: 'None of the selected bookings can be marked as delivered.'
    else
      redirect_to admin_bookings_path(list_state_params), notice: "Marked #{updated} booking(s) as delivered."
    end
  end

  def update_delivery_charge
    new_charge = params[:shipping_charges].to_s.gsub(/\s+/, '').to_f
    new_charge = 0 if new_charge < 0

    @booking.shipping_charges = new_charge
    @booking.calculate_totals!
    sync_booking_invoice_totals(@booking)

    respond_to do |format|
      format.html { redirect_to admin_booking_path(@booking), notice: 'Delivery charge updated successfully!' }
      format.json { render json: { success: true, shipping_charges: @booking.shipping_charges, total_amount: @booking.total_amount } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_booking_path(@booking), alert: "Failed to update delivery charge: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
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

  # Assign (or clear, blank value) the delivery person from the booking page.
  # The delivery app lists bookings by delivery_person_id; the name/contact
  # strings are kept in step for older screens that print them.
  def assign_delivery_person
    dp = params[:delivery_person_id].present? ? DeliveryPerson.find(params[:delivery_person_id]) : nil
    @booking.update_columns(delivery_person_id: dp&.id, delivery_person: dp&.full_name,
                            delivery_contact: dp&.mobile, updated_at: Time.current)
    notice = dp ? "Delivery person #{dp.full_name} assigned." : 'Delivery person removed.'
    redirect_to admin_booking_path(@booking), notice: notice
  rescue ActiveRecord::RecordNotFound
    redirect_to admin_booking_path(@booking), alert: 'Delivery person not found.'
  end

  def stage_transition
    @target_stage = params[:target_stage]

    unless @target_stage.present?
      redirect_to admin_booking_path(@booking), alert: 'Target stage not specified'
      return
    end

    unless @booking.next_possible_statuses.include?(@target_stage) ||
           (@booking.can_return? && @target_stage == 'returned')
      redirect_to admin_booking_path(@booking), alert: 'Invalid stage transition'
      return
    end

    # Load delivery people for shipped stage
    @delivery_people = DeliveryPerson.where(status: true).order(:first_name, :last_name) if @target_stage == 'shipped'
  end

  def process_stage_transition
    @target_stage = params[:target_stage]

    unless @target_stage.present?
      redirect_to admin_booking_path(@booking), alert: 'Target stage not specified'
      return
    end

    # Build stage transition data
    transition_data = build_transition_data

    # Update booking with stage-specific fields and transition history
    update_booking_with_transition(transition_data)

    case @target_stage
    when 'confirmed'
      process_confirmed_transition
    when 'processing'
      process_processing_transition
    when 'packed'
      process_packed_transition
    when 'shipped'
      process_shipped_transition
    when 'out_for_delivery'
      process_out_for_delivery_transition
    when 'delivered'
      process_delivered_transition
    when 'cancelled'
      process_cancelled_transition
    when 'returned'
      process_returned_transition
    else
      process_general_transition
    end
  end

  # Real-time data endpoint — polled every 30s from admin/bookings#index
  def realtime_data
    base_scope = Booking.all

    # Single GROUP BY replaces 7 separate COUNT queries
    status_counts = base_scope.group(:status).count

    stats = {
      draft:      status_counts['draft'].to_i,
      pending:    status_counts['ordered_and_delivery_pending'].to_i,
      processing: status_counts.values_at('confirmed', 'processing', 'packed').compact.sum,
      shipped:    status_counts.values_at('shipped', 'shop_pickup', 'out_for_delivery').compact.sum,
      delivered:  status_counts.values_at('delivered', 'completed').compact.sum,
      issues:     status_counts.values_at('cancelled', 'returned').compact.sum,
      total:      status_counts.values.sum,
      today_bookings: base_scope.where(created_at: Date.current.all_day).count,
      total_revenue: base_scope.where(status: [:completed, :delivered]).sum(:total_amount),
      last_updated: Time.current.strftime('%I:%M:%S %p')
    }

    # Get recent bookings (last 5) — booking_items_count counter cache avoids
    # preloading every item row (or a per-row COUNT) just to display a number
    recent_bookings = base_scope.recent.limit(5).includes(:customer).map do |booking|
      {
        id: booking.id,
        booking_number: booking.booking_number,
        customer_name: booking.customer&.display_name || booking.customer_name,
        status: booking.status,
        status_color: booking.status_color,
        status_icon: booking.status_icon,
        total_amount: booking.total_amount,
        created_at: booking.created_at.strftime('%d %b %Y %I:%M %p'),
        items_count: booking.booking_items_count
      }
    end

    render json: {
      success: true,
      stats: stats,
      recent_bookings: recent_bookings
    }
  rescue => e
    render json: {
      success: false,
      error: e.message
    }
  end

  # AJAX endpoints
  def search_products
    # cached_stock (COALESCE SUM) lets total_batch_stock/stock_status_enhanced/
    # out_of_stock?/low_stock? read the preloaded value instead of each firing
    # its own stock_batches query per product — was ~5-7 queries per result.
    store = Store.active.find_by(id: params[:store_id]) if params[:store_id].present?

    base = apply_picker_filters(Product.active, q: params[:q], category_id: nil)
                  .includes(image_attachment: :blob)
                  .limit(10)

    @products =
      if store
        # cached_stock follows Store#available_stock_for: store_inventories row
        # wins when present, store batch total is the fallback.
        sid = store.id.to_i
        batch_sum = "(SELECT COALESCE(SUM(sb.quantity_remaining), 0) FROM stock_batches sb " \
                    "WHERE sb.product_id = products.id AND sb.status = 'active' " \
                    "AND sb.quantity_remaining > 0 AND sb.store_id = #{sid})"
        inv_sum   = "(SELECT SUM(si.quantity) FROM store_inventories si " \
                    "WHERE si.product_id = products.id AND si.store_id = #{sid})"
        base.select("products.*, COALESCE(#{inv_sum}, #{batch_sum}) AS cached_stock")
      else
        # Central on-hand via the canonical rule (Product::REAL_STOCK_SQL): sum
        # of variant available_stock for variant products, central active batch
        # sum otherwise — so the picker agrees with the dashboard / product list
        # / Product Summary instead of a drifting raw batch sum.
        base.select("products.*, (#{Product::REAL_STOCK_SQL}) AS cached_stock")
      end

    render json: @products.map { |p|
      {
        id: p.id,
        text: "#{p.name} - #{p.formatted_selling_price}",
        name: p.name,
        price: p.selling_price,
        stock: p.total_batch_stock, # Use batch stock for accuracy
        stock_status: p.stock_status_enhanced,
        stock_status_text: p.stock_status_text_enhanced,
        out_of_stock: p.out_of_stock?,
        low_stock: p.low_stock?,
        minimum_threshold: p.minimum_stock_threshold,
        image_url: p.main_image ? url_for(p.main_image) : nil
      }
    }
  end

  # AJAX-driven product grid for the New Booking picker (app/views/admin/bookings/new.html.erb).
  # Renders the same server-side card partial used on initial page load, filtered
  # by search text / category / in-stock, so the browser never has to hold and
  # DOM-filter every active product at once.
  def product_picker
    store_id = params[:store_id].presence
    @products = products_for_picker(
      store_id,
      q: params[:q],
      category_id: params[:category_id],
      in_stock_only: params[:in_stock] == '1',
      limit: 60
    ).to_a
    variant_stock = variant_store_stock_map(@products, store_id)

    render partial: 'admin/bookings/product_grid',
           locals: { products: @products, store_id: store_id, variant_stock: variant_stock }, layout: false
  end

  # Polled by the scheduled-delivery reminder pop-up (shared/_delivery_reminders,
  # rendered in the admin layout). Returns today's still-open bookings that
  # have a delivery date set: timed ones from 60 min overdue up to 30 min
  # ahead are "due", the rest of today's are listed as "today".
  DELIVERY_REMINDER_CLOSED = %w[delivered cancelled returned refund].freeze
  def due_deliveries
    now   = Time.zone.now
    today = Time.zone.today
    bookings = Booking.where(expected_delivery_date: today)
                      .where.not(status: DELIVERY_REMINDER_CLOSED)
                      .order(:expected_delivery_time, :id)
                      .limit(100)
                      .select(:id, :booking_number, :customer_name, :customer_phone, :delivery_address,
                              :expected_delivery_date, :expected_delivery_time, :status)

    rows = bookings.map do |b|
      due_at = (Time.zone.parse("#{today} #{b.expected_delivery_time}") if b.expected_delivery_time.present?)
      minutes = due_at ? ((due_at - now) / 60).round : nil
      {
        id: b.id,
        booking_number: b.booking_number,
        customer_name: b.customer_name,
        customer_phone: b.customer_phone,
        address: b.delivery_address.to_s.truncate(80),
        time: b.expected_delivery_time.presence,
        time_label: b.expected_delivery_time_label,
        minutes_until: minutes,
        due: minutes && minutes.between?(-60, 30),
        status: Booking.status_label(b.status),
        url: admin_booking_path(b)
      }
    end

    render json: { date: today.iso8601, now: now.iso8601, bookings: rows }
  rescue => e
    Rails.logger.error "due_deliveries failed: #{e.message}"
    render json: { bookings: [] }
  end

  def search_customers
    q = params[:q].to_s.strip
    # Blank q (dropdown opened with nothing typed yet) lists customers
    # alphabetically instead of matching nothing, so "Show All Customers"
    # has something to show without a separate endpoint/branch.
    @customers =
      if q.present?
        Customer.where(
          "full_name ILIKE ? OR email ILIKE ? OR mobile ILIKE ?",
          "%#{q}%", "%#{q}%", "%#{q}%"
        ).order(:full_name).limit(30)
      else
        Customer.order(:full_name).limit(30)
      end

    contacts = Customer.booking_contacts_for(@customers)
    render json: @customers.map { |c|
      {
        id: c.id,
        text: "#{c.display_name} - #{c.mobile}",
        name: c.display_name,
        email: contacts[c.id][:email],
        phone: c.mobile,
        address: contacts[c.id][:address],
        is_b2b: c.is_b2b,
        gst_no: c.gst_no
      }
    }
  end

  def manage_stage
    # This will render the manage_stage.html.erb view
    @list_state = list_state_params
    @available_statuses = Booking.status_options
    @next_stages = @booking.next_possible_statuses
  end

  def update_stage
    @list_state = list_state_params
    @target_stage = params[:target_stage] || params[:booking][:status]

    unless @target_stage.present?
      redirect_to manage_stage_admin_booking_path(@booking, list_state: @list_state), alert: "Please select a target stage."
      return
    end

    begin
      # Build transition data
      transition_data = build_stage_transition_data

      # Update booking with new status and transition data
      if update_booking_with_stage_transition(transition_data)
        redirect_to admin_bookings_path(@list_state), notice: "Booking stage updated to #{Booking.status_label(@target_stage)} successfully."
      else
        redirect_to manage_stage_admin_booking_path(@booking, list_state: @list_state), alert: "Failed to update stage: #{@booking.errors.full_messages.join(', ')}"
      end
    rescue => e
      Rails.logger.error "Error in update_stage: #{e.message}"
      Rails.logger.error e.backtrace.join("\n")
      redirect_to manage_stage_admin_booking_path(@booking, list_state: @list_state), alert: "Failed to update stage: #{e.message}"
    end
  end

  private

  def set_booking
    @booking = Booking.find(params[:id])
  end

  # Read forward-carried list page/filter state from the nested `list_state`
  # param, never the top-level params (some actions, e.g. update_status,
  # use a top-level `status` param for their own purpose which would
  # otherwise collide with the list's `status` filter).
  def list_state_params
    params[:list_state]&.permit(*LIST_STATE_PARAMS)&.to_h || {}
  end

  # Keep any persisted BookingInvoice snapshot for this booking in sync with the
  # booking's freshly recalculated totals (delivery charge changes only affect total_amount).
  def sync_booking_invoice_totals(booking)
    booking.booking_invoices.each do |booking_invoice|
      booking_invoice.update!(
        subtotal: booking.subtotal,
        tax_amount: booking.tax_amount,
        discount_amount: booking.discount_amount,
        total_amount: booking.total_amount
      )
    end
  end

  # Build transition data from form parameters
  def build_transition_data
    transition_data = {
      from_stage: @booking.status,
      to_stage: @target_stage,
      timestamp: Time.current,
      user_id: current_user.id,
      user_name: current_user.full_name || current_user.email
    }

    # Add stage-specific data based on target stage
    case @target_stage
    when 'shipped'
      transition_data[:courier_service] = params[:courier_service]
      transition_data[:tracking_number] = params[:tracking_number]
      transition_data[:shipping_charges] = params[:shipping_charges]
      transition_data[:expected_delivery_date] = params[:expected_delivery_date]
    when 'processing'
      transition_data[:processing_team] = params[:processing_team]
      transition_data[:expected_completion_time] = params[:expected_completion_time]
      transition_data[:estimated_processing_time] = params[:estimated_processing_time]
    when 'packed'
      transition_data[:package_weight] = params[:package_weight]
      transition_data[:package_dimensions] = params[:package_dimensions]
      transition_data[:quality_status] = params[:quality_status]
    when 'delivered'
      transition_data[:delivery_person] = params[:delivery_person]
      transition_data[:delivery_contact] = params[:delivery_contact]
      transition_data[:delivered_to] = params[:delivered_to]
      transition_data[:delivery_time] = params[:delivery_time]
      transition_data[:customer_satisfaction] = params[:customer_satisfaction]
    when 'cancelled'
      transition_data[:cancellation_reason] = params[:cancellation_reason]
    when 'returned'
      transition_data[:return_reason] = params[:return_reason]
      transition_data[:return_condition] = params[:return_condition]
      transition_data[:refund_amount] = params[:refund_amount]
      transition_data[:refund_method] = params[:refund_method]
    end

    # Add transition notes
    transition_data[:transition_notes] = params[:transition_notes] if params[:transition_notes].present?

    transition_data
  end

  # Update booking with stage transition data
  def update_booking_with_transition(transition_data)
    # Get current stage history or initialize empty array
    current_history = @booking.stage_history.present? ? JSON.parse(@booking.stage_history) : []

    # Add new transition to history
    current_history << transition_data

    # Prepare update attributes
    update_attrs = {
      status: @target_stage,
      stage_history: current_history.to_json,
      stage_updated_at: Time.current,
      stage_updated_by: current_user.id,
      transition_notes: transition_data[:transition_notes]
    }

    # Add stage-specific fields to booking
    case @target_stage
    when 'shipped'
      update_attrs[:courier_service] = params[:courier_service] if params[:courier_service].present?
      update_attrs[:tracking_number] = params[:tracking_number] if params[:tracking_number].present?
      update_attrs[:shipping_charges] = params[:shipping_charges] if params[:shipping_charges].present?
      update_attrs[:expected_delivery_date] = params[:expected_delivery_date] if params[:expected_delivery_date].present?
    when 'processing'
      update_attrs[:processing_team] = params[:processing_team] if params[:processing_team].present?
      update_attrs[:expected_completion_time] = params[:expected_completion_time] if params[:expected_completion_time].present?
      update_attrs[:estimated_processing_time] = params[:estimated_processing_time] if params[:estimated_processing_time].present?
    when 'packed'
      update_attrs[:package_weight] = params[:package_weight] if params[:package_weight].present?
      update_attrs[:package_dimensions] = params[:package_dimensions] if params[:package_dimensions].present?
      update_attrs[:quality_status] = params[:quality_status] if params[:quality_status].present?
    when 'delivered'
      update_attrs[:delivery_person] = params[:delivery_person] if params[:delivery_person].present?
      update_attrs[:delivery_contact] = params[:delivery_contact] if params[:delivery_contact].present?
      update_attrs[:delivered_to] = params[:delivered_to] if params[:delivered_to].present?
      update_attrs[:delivery_time] = params[:delivery_time] if params[:delivery_time].present?
      update_attrs[:customer_satisfaction] = params[:customer_satisfaction] if params[:customer_satisfaction].present?
    when 'cancelled'
      update_attrs[:cancellation_reason] = params[:cancellation_reason] if params[:cancellation_reason].present?
    when 'returned'
      update_attrs[:return_reason] = params[:return_reason] if params[:return_reason].present?
      update_attrs[:return_condition] = params[:return_condition] if params[:return_condition].present?
      update_attrs[:refund_amount] = params[:refund_amount] if params[:refund_amount].present?
      update_attrs[:refund_method] = params[:refund_method] if params[:refund_method].present?
    end

    @booking.update!(update_attrs)
  rescue => e
    Rails.logger.error "Error updating booking with transition data: #{e.message}"
    raise e
  end

  def build_stage_transition_data
    transition_data = {
      from_stage: @booking.status,
      to_stage: @target_stage,
      timestamp: Time.current,
      user_id: current_user.id,
      user_name: current_user.try(:full_name) || current_user.email
    }

    # Add stage-specific data
    case @target_stage
    when 'shipped'
      transition_data[:courier_service] = params[:courier_service]
      transition_data[:tracking_number] = params[:tracking_number]
      transition_data[:shipping_charges] = params[:shipping_charges]
      transition_data[:expected_delivery_date] = params[:expected_delivery_date]
    when 'out_for_delivery'
      transition_data[:delivery_person_id] = params[:delivery_person_id]
      transition_data[:delivery_person] = params[:delivery_person]
      transition_data[:delivery_contact] = params[:delivery_contact]
    when 'delivered'
      transition_data[:delivery_person] = params[:delivery_person]
      transition_data[:delivery_time] = params[:delivery_time]
      transition_data[:customer_satisfaction] = params[:customer_satisfaction]
    when 'cancelled'
      transition_data[:cancellation_reason] = params[:cancellation_reason]
      transition_data[:refund_amount] = params[:refund_amount]
    when 'returned'
      transition_data[:return_reason] = params[:return_reason]
      transition_data[:refund_amount] = params[:refund_amount]
    end

    transition_data[:notes] = params[:transition_notes] if params[:transition_notes].present?
    transition_data
  end

  def update_booking_with_stage_transition(transition_data)
    @booking.status = @target_stage

    # Store transition-specific fields
    case @target_stage
    when 'shipped'
      @booking.tracking_number = transition_data[:tracking_number] if transition_data[:tracking_number].present?
      @booking.shipping_charges = transition_data[:shipping_charges] if transition_data[:shipping_charges].present?
      @booking.expected_delivery_date = transition_data[:expected_delivery_date] if transition_data[:expected_delivery_date].present?
      @booking.courier_service = transition_data[:courier_service] if transition_data[:courier_service].present?
    when 'delivered'
      @booking.delivery_time = transition_data[:delivery_time] if transition_data[:delivery_time].present?
      @booking.customer_satisfaction = transition_data[:customer_satisfaction] if transition_data[:customer_satisfaction].present?
      @booking.delivery_person = transition_data[:delivery_person] if transition_data[:delivery_person].present?
      @booking.delivered_to = transition_data[:delivered_to] if transition_data[:delivered_to].present?
    when 'cancelled'
      @booking.cancellation_reason = transition_data[:cancellation_reason] if transition_data[:cancellation_reason].present?
      @booking.refund_amount = transition_data[:refund_amount] if transition_data[:refund_amount].present?
    when 'returned'
      @booking.return_reason = transition_data[:return_reason] if transition_data[:return_reason].present?
      @booking.refund_amount = transition_data[:refund_amount] if transition_data[:refund_amount].present?
      @booking.return_condition = transition_data[:return_condition] if transition_data[:return_condition].present?
    when 'processing'
      @booking.processing_team = transition_data[:processing_team] if transition_data[:processing_team].present?
      @booking.estimated_processing_time = transition_data[:estimated_processing_time] if transition_data[:estimated_processing_time].present?
    when 'packed'
      @booking.package_weight = transition_data[:package_weight] if transition_data[:package_weight].present?
      @booking.package_dimensions = transition_data[:package_dimensions] if transition_data[:package_dimensions].present?
      @booking.quality_status = transition_data[:quality_status] if transition_data[:quality_status].present?
    when 'out_for_delivery'
      @booking.delivery_person = transition_data[:delivery_person] if transition_data[:delivery_person].present?
      @booking.delivery_contact = transition_data[:delivery_contact] if transition_data[:delivery_contact].present?
      @booking.delivery_person_id = transition_data[:delivery_person_id] if transition_data[:delivery_person_id].present?
    end

    # Update stage history - parse existing JSON and add new entry
    begin
      history = @booking.stage_history.present? ? JSON.parse(@booking.stage_history) : []
    rescue JSON::ParserError
      history = []
    end

    history << transition_data.stringify_keys
    @booking.stage_history = history.to_json
    @booking.stage_updated_at = Time.current
    @booking.stage_updated_by = current_user.id

    # Add notes if provided
    if transition_data[:notes].present?
      @booking.transition_notes = [@booking.transition_notes, transition_data[:notes]].compact.join("\n---\n")
    end

    @booking.save!
  rescue => e
    Rails.logger.error "Failed to update booking stage: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")
    raise e
  end

  def booking_params
    params.require(:booking).permit(
      :customer_id, :customer_name, :customer_email, :customer_phone,
      :payment_method, :payment_status, :discount_amount, :shipping_charges, :notes,
      :delivery_address, :cash_received, :change_amount, :status, :store_id,
      :booking_date, :expected_delivery_date, :is_b2b, :gstin, booking_items_attributes: [:id, :product_id, :product_variant_id, :quantity, :price, :discount_type, :discount_value, :_destroy]
    )
  end

  # Product grid for the new-booking picker. `cached_stock` is scoped to the
  # given store's active batches when a store is selected (the sale deducts from
  # that store), otherwise to central inventory (store_id IS NULL).
  # `q`/`category_id`/`in_stock_only` back the AJAX product_picker endpoint so
  # the new-booking picker doesn't have to render every active product (200+)
  # into the page up front — see #product_picker.
  def products_for_picker(store_id = nil, q: nil, category_id: nil, in_stock_only: false, limit: nil)
    if store_id.present?
      # Store-scoped picker: `cached_stock` must match Store#available_stock_for
      # (and the store-inventory / Product Summary screens) — a store_inventories
      # row is the source of truth for that store's on-hand when one exists, with
      # the store's active batch total only as the fallback. A raw batch sum
      # over-counts once store_inventories has been reconciled to a different
      # figure.
      sid = store_id.to_i
      batch_sum = "(SELECT COALESCE(SUM(sb.quantity_remaining), 0) FROM stock_batches sb " \
                  "WHERE sb.product_id = products.id AND sb.status = 'active' " \
                  "AND sb.quantity_remaining > 0 AND sb.store_id = #{sid})"
      inv_sum   = "(SELECT SUM(si.quantity) FROM store_inventories si " \
                  "WHERE si.product_id = products.id AND si.store_id = #{sid})"
      effective = "COALESCE(#{inv_sum}, #{batch_sum})"

      # eager_load (one LEFT OUTER JOIN query, or two when a `limit` is present —
      # Rails resolves the ids first, then fetches full rows for those ids so a
      # has_many join can't truncate the page) instead of includes, which would
      # fire a separate round trip per association (was up to 6 queries here).
      scope = Product.active
                     .eager_load(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)
                     .select("products.*, #{effective} AS cached_stock")
      scope = scope.where("#{effective} > 0") if in_stock_only
      scope = apply_picker_filters(scope, q: q, category_id: category_id)
      scope = scope.order(Arel.sql("CASE WHEN #{effective} > 0 THEN 0 ELSE 1 END ASC, products.name ASC"))
      return limit ? scope.limit(limit) : scope
    end

    # Central (no-store) on-hand must match the app's canonical rule
    # (Product::REAL_STOCK_SQL, also used by the dashboard, the product list and
    # the Product Summary screen): a variant product's stock is the sum of its
    # variants' available_stock, NOT a raw central batch sum — the two drift, and
    # a raw sum made variant products show a different figure (and a wrong
    # out-of-stock badge) here than everywhere else.
    real_stock = Product::REAL_STOCK_SQL
    # See the store-scoped branch above for why this is eager_load, not includes.
    scope = Product.active
                   .eager_load(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)
                   .select("products.*, (#{real_stock}) AS cached_stock")
    scope = scope.where("(#{real_stock}) > 0") if in_stock_only
    scope = apply_picker_filters(scope, q: q, category_id: category_id)
    scope = scope.order(Arel.sql("CASE WHEN (#{real_stock}) > 0 THEN 0 ELSE 1 END ASC, products.name ASC"))
    limit ? scope.limit(limit) : scope
  end

  def apply_picker_filters(scope, q:, category_id:)
    # Every typed word must appear somewhere in the name (or SKU), in any
    # order — "ghee", "cow ghee" or "a2" all find "DESI COW GHEE (A2)".
    q.to_s.split.each do |word|
      term = "%#{ActiveRecord::Base.sanitize_sql_like(word)}%"
      scope = scope.where("products.name ILIKE ? OR products.sku ILIKE ?", term, term)
    end
    scope = scope.where(category_id: category_id) if category_id.present?
    scope
  end

  # Per-variant store stock for every variant product on the picker grid, in
  # 2 queries total. The grid partial used to call Store#available_stock_for
  # per variant (2 queries each: an EXISTS check, then a SUM) for every
  # variant-select option AND again for the default-variant fallback logic —
  # on a store-scoped page with variant products that was 10-20+ round trips
  # per render, each ~250-300ms on this host. Mirrors
  # Store#available_stock_for's own rule: a store_inventories row wins
  # (even a zero-quantity one) over the store's active batch total.
  def variant_store_stock_map(products, store_id)
    return {} unless store_id.present?

    variant_ids = products.flat_map { |p| p.has_multiple_quantities? ? p.product_variants.map(&:id) : [] }
    return {} if variant_ids.empty?

    sid = store_id.to_i
    inv_by_variant = StoreInventory.where(store_id: sid, product_variant_id: variant_ids)
                                    .pluck(:product_variant_id, :quantity).to_h
    batch_by_variant = StockBatch.where(store_id: sid, status: 'active', product_variant_id: variant_ids)
                                  .group(:product_variant_id).sum(:quantity_remaining)

    variant_ids.index_with do |vid|
      inv_by_variant.key?(vid) ? inv_by_variant[vid].to_f : batch_by_variant[vid].to_f
    end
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
    stock_errors = []
    active_items = booking.booking_items.reject(&:marked_for_destruction?).select { |i| i.product_id.present? && i.quantity.to_f > 0 }
    return true if active_items.empty?

    # Preload products and variants to avoid N+1
    product_ids = active_items.map(&:product_id).uniq
    variant_ids = active_items.map(&:product_variant_id).compact.uniq
    products_by_id = Product.where(id: product_ids).index_by(&:id)
    variants_by_id = ProductVariant.where(id: variant_ids).index_by(&:id)

    # When the booking is tagged to a store, it draws down that store's stock
    # (see BookingItem#stock_batches_scope); otherwise it sells from central
    # inventory (store_id IS NULL).
    scope_store_id = booking.store_id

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
        if scope_store_id.present? && variant && (store = Store.find_by(id: scope_store_id))
          # Store-tagged sale of a variant: honour the store_inventories
          # overlay for that variant, same as the picker grid — a variant's
          # `available_stock` column is central/global and must not be used
          # once stock has been moved into a store.
          available_stock = store.available_stock_for(product.id, variant.id).to_f
        else
          available_stock = variant ? variant.available_stock.to_f : 0.0
        end
      elsif scope_store_id.present? && (store = Store.find_by(id: scope_store_id))
        # Store-tagged sale: honour the store_inventories overlay, same as the
        # picker grid and Store#available_stock_for.
        available_stock = store.available_stock_for(product.id).to_f
      else
        available_stock = StockBatch.available_for_product(product.id, store_id: scope_store_id).sum(:quantity_remaining).to_f
      end

      # For updates, add back the current item's quantity if it exists
      held = 0
      if is_update && item.persisted? && item.quantity_changed? &&
         !item.product_id_changed? && !item.product_variant_id_changed?
        held = (item.quantity_was || 0).to_f
        available_stock += held
      end

      if item.quantity > available_stock
        stock_errors << {
          product: product,
          requested: item.quantity,
          available: available_stock,
          held: held,
          item: item
        }
      end
    end

    if stock_errors.any?
      stock_errors.each do |error|
        booking.errors.add(:base, stock_error_message(error))

        # Also add error to the specific booking item (shown on its row)
        error[:item].errors.add(:quantity, stock_error_message(error))
      end

      flash.now[:alert] = "Out of stock: #{stock_errors.map { |e| stock_error_message(e) }.join('; ')}"

      return false
    end

    true
  end

  # Stage transition processing methods
  def process_confirmed_transition
    # The booking status and data have already been updated in update_booking_with_transition
    # Just need to provide the redirect response

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking confirmed successfully!' }
      format.json { render json: { success: true, message: 'Booking confirmed successfully!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error confirming booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_processing_transition
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking moved to processing!' }
      format.json { render json: { success: true, message: 'Booking moved to processing!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error processing booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_packed_transition
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as packed!' }
      format.json { render json: { success: true, message: 'Booking marked as packed!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error packing booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_shipped_transition
    # Validation for required fields
    unless params[:courier_service].present? && params[:tracking_number].present?
      respond_to do |format|
        format.html { redirect_to admin_bookings_path, alert: 'Courier service and tracking number are required for shipping' }
        format.json { render json: { success: false, error: 'Courier service and tracking number are required for shipping' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as shipped with tracking details!' }
      format.json { render json: { success: true, message: 'Booking marked as shipped with tracking details!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error shipping booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_out_for_delivery_transition
    # Validation for required fields
    unless params[:delivery_person_id].present?
      respond_to do |format|
        format.html { redirect_to manage_stage_admin_booking_path(@booking), alert: 'Please select a delivery person for out for delivery' }
        format.json { render json: { success: false, error: 'Please select a delivery person for out for delivery' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as out for delivery with delivery person assigned!' }
      format.json { render json: { success: true, message: 'Booking marked as out for delivery with delivery person assigned!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error updating delivery status: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_delivered_transition
    # Auto-transition to completed as per original logic
    @booking.update!(status: :completed)

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as delivered and completed!' }
      format.json { render json: { success: true, message: 'Booking marked as delivered and completed!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error marking as delivered: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_cancelled_transition
    unless params[:cancellation_reason].present?
      respond_to do |format|
        format.html { redirect_to admin_bookings_path, alert: 'Cancellation reason is required' }
        format.json { render json: { success: false, error: 'Cancellation reason is required' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking cancelled successfully!' }
      format.json { render json: { success: true, message: 'Booking cancelled successfully!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error cancelling booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_returned_transition
    unless params[:return_reason].present?
      respond_to do |format|
        format.html { redirect_to admin_bookings_path, alert: 'Return reason is required' }
        format.json { render json: { success: false, error: 'Return reason is required' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Return processed successfully!' }
      format.json { render json: { success: true, message: 'Return processed successfully!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error processing return: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_general_transition
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: "Booking updated to #{Booking.status_label(@target_stage)}!" }
      format.json { render json: { success: true, message: "Booking updated to #{Booking.status_label(@target_stage)}!", status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error updating booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  # Generate immediate invoice for paid booking
  def generate_immediate_invoice_for_booking(booking)
    booking.generate_quick_invoice!
  end
end