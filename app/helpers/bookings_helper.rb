module BookingsHelper
  # The booking pages under admin/bookings are shared by the admin and store
  # logins; links go through this so each login stays in its own area.
  def booking_area
    controller_path.start_with?('store_admin/') ? :store_admin : :admin
  end
end
