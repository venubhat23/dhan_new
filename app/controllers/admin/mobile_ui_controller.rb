class Admin::MobileUiController < ActionController::Base
  include ActionController::Flash
  include ActionController::RequestForgeryProtection
  include Rails.application.routes.url_helpers
  include ActionView::Helpers::NumberHelper

  layout 'mobile_ui'
  protect_from_forgery with: :exception

  MOBILE_USERNAME = 'admin'.freeze
  MOBILE_PASSWORD = 'admin123'.freeze

  before_action :authenticate_mobile!, except: [:login, :do_login]

  # ── Auth ──────────────────────────────────────────────────────────────────
  def login
    redirect_to admin_mobile_ui_bookings_path if session[:mobile_ui_auth]
  end

  def do_login
    # Username is case-insensitive (mobile keyboards auto-capitalize); password
    # is exact but trimmed of stray leading/trailing whitespace from autofill.
    if params[:username].to_s.strip.casecmp?(MOBILE_USERNAME) &&
       params[:password].to_s.strip == MOBILE_PASSWORD
      session[:mobile_ui_auth] = true
      redirect_to admin_mobile_ui_bookings_path
    else
      flash.now[:error] = 'Invalid username or password'
      render :login, status: :unprocessable_entity
    end
  end

  def logout
    session.delete(:mobile_ui_auth)
    redirect_to admin_mobile_ui_login_path
  end

  # ── Bookings list ─────────────────────────────────────────────────────────
  def index
    @bookings = Booking.includes(:customer, :booking_items, :booking_invoices)
                       .order(created_at: :desc)

    if params[:search].present?
      q = "%#{params[:search]}%"
      @bookings = @bookings.where(
        'booking_number LIKE ? OR customer_name LIKE ? OR customer_phone LIKE ?',
        q, q, q
      )
    end

    if params[:status].present? && params[:status] != ''
      @bookings = @bookings.where(status: Booking.status_filter_values(params[:status]))
    end

    if params[:customer_id].present?
      @bookings = @bookings.where(customer_id: params[:customer_id])
    end

    @total = @bookings.count
    @bookings = @bookings.page(params[:page]).per(15)
    preload_associated_invoices(@bookings)

    @customers = Customer.select(:id, :full_name)
                          .order(:full_name)
  end

  # ── New Booking ───────────────────────────────────────────────────────────
  def new_booking
    @preselected_customer = Customer.find_by(id: params[:customer_id]) if params[:customer_id].present?
    @products = load_mobile_products
    @customers = Customer.select(:id, :full_name, :email, :mobile)
                         .order(:full_name)
  end

  def create_booking
    @booking = Booking.new(mobile_booking_params)
    # Tagged separately from 'admin' so these show up with their own "Admin
    # Mobile UI" label in the /admin/bookings list instead of blending into
    # regular desktop-admin bookings.
    @booking.booked_by = 'mobile_ui'
    @booking.booking_date = Time.current unless @booking.booking_date.present?
    @booking.status ||= Booking::DEFAULT_STATUS

    # Clean discount
    raw_discount = params.dig(:booking, :discount_amount).to_s.gsub(/\s+/, '').strip
    @booking.discount_amount = raw_discount.to_f > 0 ? raw_discount.to_f : 0

    payment_status_param = params.dig(:booking, :payment_status)

    if @booking.save
      # Re-calculate and set payment status
      @booking.calculate_totals
      @booking.payment_status = payment_status_param == 'paid' ? :paid : :unpaid
      @booking.save!

      # Generate the invoice immediately regardless of payment status — mirrors
      # Admin::BookingsController#create. The invoice's own payment_status
      # mirrors the booking's (paid vs unpaid), so an unpaid booking still gets
      # an unpaid invoice rather than no invoice at all.
      invoice_notice = ""
      begin
        invoice = @booking.generate_quick_invoice!
        if invoice
          invoice_notice = " Invoice ##{invoice.invoice_number} generated (#{@booking.payment_status_paid? ? 'paid' : 'unpaid'})."
        end
      rescue => e
        Rails.logger.error "Mobile UI: Failed to generate invoice for booking ##{@booking.id}: #{e.message}"
        invoice_notice = " Note: Invoice generation failed."
      end

      redirect_to admin_mobile_ui_bookings_path,
                  notice: "Booking ##{@booking.booking_number} created successfully!#{invoice_notice}"
    else
      @products = load_mobile_products
      @customers = Customer.select(:id, :full_name, :email, :mobile)
                           .order(:full_name)
      @preselected_customer = Customer.find_by(id: mobile_booking_params[:customer_id])
      flash.now[:error] = @booking.errors.full_messages.join(', ')
      render :new_booking, status: :unprocessable_entity
    end
  end

  # ── Booking Show / Edit ───────────────────────────────────────────────────
  def show_booking
    @booking = Booking.includes(:customer, booking_items: :product, booking_invoices: []).find(params[:id])
  end

  def edit_booking
    @booking = Booking.includes(:customer, booking_items: :product).find(params[:id])
  end

  def update_booking
    @booking = Booking.find(params[:id])
    if @booking.update(mobile_update_booking_params)
      redirect_to admin_mobile_ui_show_booking_path(@booking), notice: 'Booking updated successfully.'
    else
      render :edit_booking, status: :unprocessable_entity
    end
  end

  # ── Invoice Show / Edit ────────────────────────────────────────────────────
  # Reuses the exact admin/invoices show & edit templates (same GST/line-item
  # logic as the desktop pages) but without the desktop admin layout, so the
  # mobile UI never bounces users into the sidebar-wrapped admin chrome.
  def show_invoice
    @invoice = Invoice.find(params[:id])
    @invoice_items = @invoice.invoice_items.includes(:product, :milk_delivery_task)
    render template: 'admin/invoices/show', layout: false, locals: { mobile_ui: true }
  end

  def edit_invoice
    @invoice = Invoice.find(params[:id])
    @invoice_items = @invoice.invoice_items.includes(:milk_delivery_task, product: :product_variants)
    # admin/invoices/edit is a content fragment (unlike show, which is a full standalone
    # document) — it needs the mobile_ui layout to supply Bootstrap CSS/JS, or it renders
    # as unstyled white HTML.
    render template: 'admin/invoices/edit', locals: { mobile_ui: true }
  end

  # ── Price List ────────────────────────────────────────────────────────────
  def price_list
    products = Product.joins(:category)
                      .joins("LEFT JOIN stock_batches ON stock_batches.product_id = products.id
                              AND stock_batches.status = 'active'
                              AND stock_batches.quantity_remaining > 0
                              AND stock_batches.store_id IS NULL")
                      .select("products.*, COALESCE(SUM(stock_batches.quantity_remaining), 0) AS cached_stock,
                               categories.name AS cat_name")
                      .group("products.id, categories.id, categories.name")
                      .order("categories.name ASC, products.name ASC")

    if params[:category_id].present?
      products = products.where(products: { category_id: params[:category_id] })
    end

    if params[:search].present?
      q = "%#{params[:search]}%"
      products = products.where("products.name ILIKE ? OR products.sku ILIKE ?", q, q)
    end

    products = products.includes(:product_variants)

    @categories = Category.order(:name)
    # Group by category_id so products sharing a category are correctly grouped
    @products_by_category = products.group_by { |p| [p.category_id, p.cat_name] }
  end

  # ── Vendors ───────────────────────────────────────────────────────────────
  def vendors
    @vendors = Vendor.includes(:vendor_purchases, :stock_batches).order(created_at: :desc)
    @vendors = @vendors.where('name ILIKE ?', "%#{params[:search]}%") if params[:search].present?
    @vendors = @vendors.where(status: params[:status]) if params[:status].present?

    @total_vendors  = Vendor.count
    @active_vendors = Vendor.active.count
    @total_outstanding = Vendor.all.sum(&:outstanding_balance)

    @vendors = @vendors.page(params[:page]).per(15)
  end

  def new_vendor
    @vendor = Vendor.new(payment_type: 'Paid', status: true)
    @back_url = params[:back_url].presence || admin_mobile_ui_vendors_path
  end

  def create_vendor
    @vendor = Vendor.new(vendor_params)
    @vendor.status = true if @vendor.status.nil?

    if @vendor.save
      if params[:go_to_purchase] == '1'
        redirect_to admin_mobile_ui_new_vendor_purchase_path(vendor_id: @vendor.id),
                    notice: "Vendor '#{@vendor.name}' created! Now add the purchase."
      else
        redirect_to admin_mobile_ui_vendors_path, notice: "Vendor '#{@vendor.name}' created successfully!"
      end
    else
      @back_url = params[:back_url].presence || admin_mobile_ui_vendors_path
      flash.now[:error] = @vendor.errors.full_messages.join(', ')
      render :new_vendor, status: :unprocessable_entity
    end
  end

  def toggle_vendor_status
    vendor = Vendor.find(params[:id])
    vendor.update(status: !vendor.status)
    redirect_to admin_mobile_ui_vendors_path(search: params[:search], status: params[:status]),
                notice: "Vendor #{vendor.status? ? 'activated' : 'deactivated'}."
  end

  # ── Vendor Purchases ──────────────────────────────────────────────────────
  def new_vendor_purchase
    @vendor_purchase = VendorPurchase.new
    @vendor_purchase.vendor_purchase_items.build
    @vendors  = Vendor.active.order(:name)
    @products = Product.active.includes(:product_variants).order(:name)
    @preselected_vendor_id = params[:vendor_id]
  end

  def create_vendor_purchase
    @vendor_purchase = VendorPurchase.new(vendor_purchase_params)
    @vendor_purchase.status = 'pending'

    if @vendor_purchase.save
      redirect_to admin_mobile_ui_vendors_path,
                  notice: "Purchase ##{@vendor_purchase.purchase_number} created and stock batches generated!"
    else
      @vendors  = Vendor.active.order(:name)
      @products = Product.active.includes(:product_variants).order(:name)
      @preselected_vendor_id = params.dig(:vendor_purchase, :vendor_id)
      flash.now[:error] = @vendor_purchase.errors.full_messages.join(', ')
      render :new_vendor_purchase, status: :unprocessable_entity
    end
  end

  # ── Quick Customer ────────────────────────────────────────────────────────
  def new_customer
    @customer = Customer.new
    @back_url = params[:back_url].presence || admin_mobile_ui_bookings_path
  end

  def check_mobile
    mobile = normalize_mobile_for_lookup(params[:mobile])
    customer = mobile.present? ? Customer.find_by(mobile: mobile) : nil

    if customer
      render json: {
        exists: true,
        customer: { id: customer.id, name: customer.display_name, mobile: customer.mobile, email: customer.email }
      }
    else
      render json: { exists: false }
    end
  end

  def search_by_name
    query = params[:name].to_s.strip

    if query.length >= 2
      customers = Customer.where("full_name ILIKE :q", q: "%#{query}%").limit(5)

      render json: {
        customers: customers.map { |c| { id: c.id, name: c.display_name, mobile: c.mobile, email: c.email } }
      }
    else
      render json: { customers: [] }
    end
  end

  def create_customer
    # Safety net: if a customer with this mobile already exists, proceed with
    # them instead of hitting the mobile uniqueness validation and failing.
    existing_customer = Customer.find_by(mobile: normalize_mobile_for_lookup(params[:customer][:mobile]))
    if existing_customer
      redirect_to admin_mobile_ui_new_booking_path(customer_id: existing_customer.id),
                  notice: "A customer with this phone number already exists (#{existing_customer.display_name}). Proceeding with the existing customer."
      return
    end

    @customer = Customer.new
    @customer.full_name  = params[:customer][:full_name].to_s.strip
    @customer.mobile     = params[:customer][:mobile].to_s.strip
    @customer.email      = params[:customer][:email].to_s.strip.presence
    @customer.notes      = params[:customer][:notes].to_s.strip.presence

    generated_password  = Customer.login_password_for(params[:customer][:password])
    @customer.password              = generated_password
    @customer.password_confirmation = generated_password
    @customer.auto_generated_password = generated_password

    if @customer.save
      @customer.ensure_login_user!(generated_password)
      redirect_to admin_mobile_ui_new_booking_path(customer_id: @customer.id),
                  notice: "Customer created! Now add products and complete the booking."
    else
      @back_url = params[:back_url].presence || admin_mobile_ui_bookings_path
      render :new_customer, status: :unprocessable_entity
    end
  end

  private

  # Batch-preload associated_invoice for bookings with no BookingInvoice,
  # replacing up to N individual LIKE queries (one per booking) with a single query.
  def preload_associated_invoices(bookings)
    bookings_without_bi = bookings.select { |b| b.booking_invoices.empty? }
    return if bookings_without_bi.empty?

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

  def normalize_mobile_for_lookup(mobile)
    Customer.new.send(:normalize_indian_mobile, mobile.to_s)
  end

  def authenticate_mobile!
    redirect_to admin_mobile_ui_login_path unless session[:mobile_ui_auth]
  end

  def mobile_update_booking_params
    params.require(:booking).permit(:status, :payment_status, :payment_method, :notes, :discount_amount)
  end

  def vendor_params
    params.require(:vendor).permit(:name, :phone, :email, :address, :gst_no, :payment_type, :opening_balance, :status)
  end

  def vendor_purchase_params
    params.require(:vendor_purchase).permit(
      :vendor_id, :purchase_date, :notes, :paid_amount,
      vendor_purchase_items_attributes: [:id, :product_id, :product_variant_id, :quantity, :purchase_price, :selling_price, :_destroy]
    )
  end

  def mobile_booking_params
    params.require(:booking).permit(
      :customer_id, :customer_name, :customer_email, :customer_phone,
      :payment_method, :payment_status, :discount_amount, :shipping_charges, :notes,
      :delivery_address, :cash_received, :change_amount, :status, :booking_date,
      booking_items_attributes: [:product_id, :product_variant_id, :quantity, :price]
    )
  end

  def load_mobile_products
    Product.active
           .includes(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)
           .joins("LEFT JOIN stock_batches ON stock_batches.product_id = products.id
                   AND stock_batches.status = 'active'
                   AND stock_batches.quantity_remaining > 0
                   AND stock_batches.store_id IS NULL")
           .select("products.*, COALESCE(SUM(stock_batches.quantity_remaining), 0) AS cached_stock")
           .group("products.id")
           .order(Arel.sql(
             "CASE WHEN COALESCE(SUM(stock_batches.quantity_remaining), 0) > 0 THEN 0 ELSE 1 END ASC,
              products.name ASC"
           ))
  end
end
