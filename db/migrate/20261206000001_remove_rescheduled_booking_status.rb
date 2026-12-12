# The "Rescheduled" booking stage was removed (2026-12-06). Any booking still
# in it goes back to Delivery Pending; Booking::LEGACY_STATUS_MAP maps the value
# for anything that still sends it (older mobile app builds).
class RemoveRescheduledBookingStatus < ActiveRecord::Migration[8.0]
  def up
    execute "UPDATE bookings SET status = 'ordered_and_delivery_pending' WHERE status = 'rescheduled'"
  end

  def down
    # Irreversible data change; nothing to restore.
  end
end
