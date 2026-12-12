# Data migration (2026-12-06): every customer that has no login User yet (e.g.
# customers added from the mobile app / bookings) gets one, on the default
# password Customer::DEFAULT_LOGIN_PASSWORD ("dhan@123"), logging in by mobile
# when they have no email. Customers who already have a login keep their
# password. Safe to re-run: Customer#ensure_login_user! skips linked ones.
class CreateLoginsForCustomersWithoutOne < ActiveRecord::Migration[8.0]
  def up
    created = skipped = 0
    Customer.where.not(mobile: [nil, '']).find_each do |customer|
      next if customer.linked_user

      if customer.ensure_login_user!(Customer::DEFAULT_LOGIN_PASSWORD)
        created += 1
      else
        skipped += 1
        say "Customer ##{customer.id} (#{customer.mobile}): no login created (mobile/email already used by another user)"
      end
    end
    say "Created #{created} customer logins, skipped #{skipped}"
  end

  def down
    # Data only; the created logins are left in place.
  end
end
