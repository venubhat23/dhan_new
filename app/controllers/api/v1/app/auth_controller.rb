# POST /api/v1/app/auth/login           ONE login for every mobile app user:
#                                       mobile + password → admin, delivery person
#                                       or customer (see `role` in the response)
# POST /api/v1/app/auth/delivery_login  legacy delivery-only login (kept for old builds)
# GET  /api/v1/app/auth/me              who the token belongs to (admin / delivery)
class Api::V1::App::AuthController < Api::V1::App::BaseController
  skip_before_action :authenticate!, only: [:login, :delivery_login]

  # Tries admin → delivery person → customer with the same mobile number and
  # returns the first account whose password matches. Customer tokens are the
  # same tokens /api/v1/mobile issues, so they work on the customer endpoints
  # (/api/v1/app/ecommerce/*, /customer/*, /settings/*, /banners).
  def login
    login = (params[:mobile].presence || params[:username].presence || params[:email].presence).to_s.strip
    password = params[:password].to_s
    return render_error('Mobile and password are required', :unprocessable_entity) if login.blank? || password.blank?

    blocked = nil

    admin = find_admin(login)
    if admin&.valid_password?(password)
      return login_admin(admin) if active_admin?(admin)
      blocked = 'This admin account is disabled'
    end

    dp = find_delivery_person(login)
    if dp && delivery_password_ok?(dp, password)
      return login_delivery_person(dp) if dp.status
      blocked ||= 'This delivery account is inactive'
    end

    customer, user = find_customer_with_password(login, password)
    if customer
      return login_customer(customer, user) if customer.active? && user.status != false && user.deleted_at.nil?
      blocked ||= 'This customer account is inactive'
    end

    blocked ? render_error(blocked, :forbidden) : render_error('Invalid mobile or password', :unauthorized)
  end

  def delivery_login
    login = params[:mobile].presence || params[:username].presence || params[:email].presence
    password = params[:password].to_s
    return render_error('Mobile and password are required', :unprocessable_entity) if login.blank? || password.blank?

    dp = find_delivery_person(login.to_s.strip)
    unless dp && delivery_password_ok?(dp, password)
      return render_error('Invalid mobile or password', :unauthorized)
    end
    return render_error('This delivery account is inactive', :forbidden) unless dp.status

    render_success({ token: self.class.issue_token('delivery_person', dp.id), token_type: 'Bearer',
                     expires_in: TOKEN_TTL.to_i, role: 'delivery_person', delivery_person: delivery_person_json(dp) },
                   message: 'Login successful')
  end

  def me
    if current_admin
      render_success({ role: 'admin', user: admin_json(current_admin) })
    else
      render_success({ role: 'delivery_person', delivery_person: delivery_person_json(current_delivery_person) })
    end
  end

  private

  def login_admin(user)
    user.update_columns(last_login_at: Time.current, login_count: user.login_count.to_i + 1) rescue nil
    render_success({ token: self.class.issue_token('admin', user.id), token_type: 'Bearer',
                     expires_in: TOKEN_TTL.to_i, role: 'admin', user: admin_json(user) },
                   message: 'Login successful')
  end

  def login_delivery_person(dp)
    render_success({ token: self.class.issue_token('delivery_person', dp.id), token_type: 'Bearer',
                     expires_in: TOKEN_TTL.to_i, role: 'delivery_person', delivery_person: delivery_person_json(dp) },
                   message: 'Login successful')
  end

  # Same token format as Api::V1::Mobile::AuthenticationController#generate_token
  # (user_id = the customer's linked User), which Mobile::BaseController#authenticate_customer! expects.
  def login_customer(customer, user)
    token = JWT.encode({ user_id: user.id, role: 'customer', customer_id: customer.id, exp: TOKEN_TTL.from_now.to_i },
                       Rails.application.secret_key_base)
    render_success({ token: token, token_type: 'Bearer', expires_in: TOKEN_TTL.to_i, role: 'customer',
                     customer: customer_login_json(customer) },
                   message: 'Login successful')
  end

  # Returns [customer, linked_user] when a customer with this mobile/email has
  # the given password (on the linked User, or on the customer itself).
  def find_customer_with_password(login, password)
    customers = []
    customers += Customer.where('LOWER(email) = ?', login.downcase).to_a if login.include?('@')
    digits = login.gsub(/\D/, '').last(10)
    if digits.length == 10
      customers += Customer.where("RIGHT(REGEXP_REPLACE(mobile, '\\D', '', 'g'), 10) = ?", digits).to_a
    end

    customers.uniq.each do |c|
      user = c.linked_user
      next unless user # the customer endpoints authenticate via the linked User

      ok = user.valid_password?(password) ||
           (c.password_digest.present? && c.authenticate(password).present?)
      return [c, user] if ok
    end
    [nil, nil]
  end

  def customer_login_json(c)
    { id: c.id, name: c.display_name, mobile: c.mobile, whatsapp_number: c.whatsapp_number,
      email: c.real_email? ? c.email : nil, address: c.address, shipping_address: c.shipping_address,
      landmark: c.landmark, latitude: c.latitude, longitude: c.longitude, is_b2b: c.is_b2b }
  end

  def find_admin(login)
    scope = User.where(user_type: 'admin')
    user = scope.find_by('LOWER(email) = ?', login.downcase)
    return user if user

    digits = login.gsub(/\D/, '').last(10)
    return nil unless digits.length == 10

    scope.where("RIGHT(REGEXP_REPLACE(mobile, '\\D', '', 'g'), 10) = ?", digits).first
  end

  def find_delivery_person(login)
    dp = DeliveryPerson.find_by('LOWER(email) = ?', login.downcase)
    return dp if dp

    digits = login.gsub(/\D/, '').last(10)
    return nil unless digits.length == 10

    DeliveryPerson.where("RIGHT(REGEXP_REPLACE(mobile, '\\D', '', 'g'), 10) = ?", digits).first
  end

  # Admin → Delivery Persons sets the password on the DeliveryPerson when
  # creating, but editing only changes the linked User (user_type
  # 'delivery_person', same email) — so accept either.
  def delivery_password_ok?(dp, password)
    return true if dp.password_digest.present? && dp.authenticate(password)

    user = User.find_by(email: dp.email, user_type: 'delivery_person') if dp.email.present?
    user.present? && user.valid_password?(password)
  end

  def admin_json(u)
    { id: u.id, name: [u.first_name, u.last_name].compact_blank.join(' '), email: u.email, mobile: u.mobile, user_type: u.user_type }
  end

  def delivery_person_json(dp)
    { id: dp.id, name: dp.display_name, mobile: dp.mobile, email: dp.email, vehicle_type: dp.vehicle_type,
      vehicle_number: dp.vehicle_number }
  end
end
