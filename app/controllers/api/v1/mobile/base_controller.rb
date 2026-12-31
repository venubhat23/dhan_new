class Api::V1::Mobile::BaseController < ApplicationController
  skip_before_action :verify_authenticity_token
  skip_before_action :authenticate_user!
  skip_load_and_authorize_resource
  before_action :set_default_response_format

  # Override devise's authenticate_user! to prevent HTML redirects
  def authenticate_user!
    # For mobile APIs, we don't want to redirect to HTML login page
    # This method will be overridden by specific authentication methods
  end

  private

  def set_default_response_format
    request.format = :json
  end

  def authenticate_customer!
    Rails.logger.info "=== AUTHENTICATION START ==="
    token = request.headers['Authorization']&.split(' ')&.last
    Rails.logger.info "Token extracted: #{token&.first(20)}..."

    if token.blank?
      Rails.logger.info "No token found"
      return render json: {
        success: false,
        message: 'Authorization token is required'
      }, status: :unauthorized
    end

    begin
      Rails.logger.info "Attempting to decode token..."
      decoded_token = JWT.decode(token, Rails.application.secret_key_base)[0]
      Rails.logger.info "Token decoded successfully: #{decoded_token}"
      user_id = decoded_token['user_id']
      role = decoded_token['role']

      case role
      when 'customer'
        # For customers, user_id is the User record ID, need to find associated Customer.
        # One JOIN instead of User.find + Customer.find_by (two round trips per request).
        @current_user = Customer.joins('INNER JOIN users ON users.email = customers.email')
                                .where(users: { id: user_id })
                                .take
        # Customers without a real email (User has the <mobile>@no-email.invalid
        # placeholder): the unified /api/v1/app/auth/login token carries the
        # Customer id — accept it only if that customer's linked User is this user.
        if @current_user.nil? && decoded_token['customer_id'].present?
          candidate = Customer.find_by(id: decoded_token['customer_id'])
          @current_user = candidate if candidate&.linked_user&.id == user_id
        end
        if @current_user.nil?
          # Keep the original outcomes: unknown user -> RecordNotFound ('User not found'),
          # known user without a matching customer -> 'Customer account not found'.
          User.find(user_id)
          return render json: {
            success: false,
            message: 'Customer account not found'
          }, status: :unauthorized
        end
      when 'agent'
        @current_user = User.find(user_id)
      when 'sub_agent'
        @current_user = SubAgent.find(user_id)
      else
        return render json: {
          success: false,
          message: 'Invalid user role'
        }, status: :unauthorized
      end

      if @current_user.nil?
        return render json: {
          success: false,
          message: 'User not found'
        }, status: :unauthorized
      end

    rescue JWT::DecodeError => e
      render json: {
        success: false,
        message: 'Invalid authorization token'
      }, status: :unauthorized
    rescue ActiveRecord::RecordNotFound => e
      render json: {
        success: false,
        message: 'User not found'
      }, status: :unauthorized
    end
  end

  # Accepts a delivery-app login (/api/v1/app/auth/login) as well as a customer.
  # current_customer stays nil for a delivery person.
  def authenticate_customer_or_delivery_person!
    token = request.headers['Authorization'].to_s.split(' ').last
    account = Api::V1::App::BaseController.account_from_token(token) if token.present?
    return @current_user = account if account.is_a?(DeliveryPerson)

    authenticate_customer!
  end

  def current_delivery_login
    current_user if current_user.is_a?(DeliveryPerson)
  end

  def current_user
    @current_user
  end

  def current_customer
    current_user if current_user.is_a?(Customer)
  end

  def current_agent
    current_user if current_user.is_a?(User)
  end

  def current_sub_agent
    current_user if current_user.is_a?(SubAgent)
  end


  # Helper method to handle errors
  def render_error(message, status = :bad_request, errors = nil)
    response = {
      success: false,
      message: message
    }
    response[:errors] = errors if errors.present?

    render json: response, status: status
  end

  # Helper method to handle success
  def render_success(data = nil, message = nil)
    response = { success: true }
    response[:message] = message if message.present?
    response[:data] = data if data.present?

    render json: response
  end

  # Helper method for consistent JSON responses (used by EcommerceController)
  def json_response(data, status = :ok)
    render json: data, status: status
  end
end