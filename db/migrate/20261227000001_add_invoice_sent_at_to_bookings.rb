# When the invoice was sent to the customer; NULL = still to be sent.
class AddInvoiceSentAtToBookings < ActiveRecord::Migration[8.0]
  def change
    add_column :bookings, :invoice_sent_at, :datetime
  end
end
