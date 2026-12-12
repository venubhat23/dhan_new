# Data migration (2026-12-06, user request): EVERY existing customer's password
# becomes Customer::DEFAULT_LOGIN_PASSWORD ("dhan@123").
#  - customers without a login get one (mobile login when there's no email)
#  - their linked customer-type User (app login) gets the new password
#  - the customer's own password_digest + auto_generated_password (web login and
#    the password shown on the admin page) are set to it too
# Only users with user_type 'customer' are touched — never admin/staff accounts,
# even if they share an email/mobile with a customer.
class ResetAllCustomerPasswordsToDefault < ActiveRecord::Migration[8.0]
  def up
    pwd = Customer::DEFAULT_LOGIN_PASSWORD
    # Hash once, reuse for every row (bcrypt per row would take minutes).
    user_hash     = User.new(password: pwd).encrypted_password
    customer_hash = BCrypt::Password.create(pwd)

    user_ids = []
    created = 0
    Customer.find_each do |customer|
      user = customer.linked_user
      if user.nil? && customer.mobile.present?
        user = customer.ensure_login_user!(pwd)
        created += 1 if user
      end
      user_ids << user.id if user && user.user_type == 'customer'
    end

    users = User.where(id: user_ids.uniq, user_type: 'customer').update_all(encrypted_password: user_hash, updated_at: Time.current)
    cust_cols = { password_digest: customer_hash }
    cust_cols[:auto_generated_password] = pwd if Customer.column_names.include?('auto_generated_password')
    customers = Customer.update_all(cust_cols)

    say "Customers updated: #{customers}; customer logins updated: #{users}; new logins created: #{created}"
  end

  def down
    # Old passwords can't be restored.
  end
end
