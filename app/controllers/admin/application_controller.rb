class Admin::ApplicationController < ApplicationController
  before_action :ensure_admin

  # Disable CanCanCan for admin controllers
  skip_authorization_check if respond_to?(:skip_authorization_check)
  skip_load_and_authorize_resource if respond_to?(:skip_load_and_authorize_resource)

  # Override ExceptionHandler for admin controllers
  rescue_from ActiveRecord::RecordNotFound do |e|
    respond_to do |format|
      format.html { redirect_to request.referer || root_path, alert: e.message }
      format.json { render json: { message: e.message }, status: :not_found }
    end
  end

  # Override RecordInvalid to handle form errors properly in admin
  rescue_from ActiveRecord::RecordInvalid do |e|
    respond_to do |format|
      format.html { redirect_to request.referer || root_path, alert: e.message }
      format.json { render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity }
    end
  end

  # Override CanCan authorization - make it public
  def authorize!(action, resource, *args)
    # Always allow for admin users
    if current_user&.admin? || current_user&.user_type == 'admin'
      return true
    end
    # Fall back to normal CanCan authorization
    super
  end

  # Override CanCan resource loading
  def load_and_authorize_resource
    # Skip for admin users
    return true if current_user&.admin? || current_user&.user_type == 'admin'
    super
  end

  private

  # Month picker (<input type="month">) sends "YYYY-MM", which Date.parse
  # rejects. Accepts that or a full date; falls back to the current month.
  def parse_month_param(value)
    return Date.current.beginning_of_month if value.blank?
    str = value.to_s.strip
    str = "#{str}-01" if str.match?(/\A\d{4}-\d{2}\z/)
    Date.iso8601(str).beginning_of_month
  rescue Date::Error, ArgumentError
    Date.current.beginning_of_month
  end

  def ensure_admin
    unless current_user&.admin? || current_user&.user_type == 'admin'
      redirect_to root_path, alert: 'Access denied. Admin privileges required.'
    end
  end
end