class DeliveryPerson < ApplicationRecord
  has_one_attached :profile_picture
  has_one_attached :license_document
  has_one_attached :vehicle_document
  has_many :bookings, dependent: :nullify
  has_many :milk_delivery_tasks, dependent: :nullify

  # App login password when none is typed in (same as customers).
  DEFAULT_LOGIN_PASSWORD = Customer::DEFAULT_LOGIN_PASSWORD

  # Password authentication
  has_secure_password

  # Define enum first (Rails 7 syntax)
  # The column is a string, so the stored values must be strings: with integers
  # every saved vehicle type read back as nil and edits failed validation.
  enum :vehicle_type, { bike: '0', scooter: '1', car: '2', truck: '3', van: '4' }

  validates :first_name, presence: true, length: { minimum: 2, maximum: 50 }
  validates :last_name, presence: true, length: { minimum: 2, maximum: 50 }
  validates :email, presence: true, uniqueness: { case_sensitive: false }, format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :mobile, presence: true, uniqueness: true
  # 10 digits; only checked when changed so older records stay editable.
  validates :mobile, format: { with: /\A\d{10}\z/, message: 'must be a 10 digit number' },
                     allow_blank: true, if: :will_save_change_to_mobile?
  validates :vehicle_type, presence: true
  validates :vehicle_number, presence: true, uniqueness: { case_sensitive: false }
  validates :license_number, presence: true, uniqueness: { case_sensitive: false }
  validates :address, presence: true
  validates :city, presence: true
  validates :state, presence: true
  validates :pincode, presence: true, format: { with: /\A[0-9]{6}\z/, message: "must be a 6-digit number" }
  validates :emergency_contact_name, presence: true
  validates :emergency_contact_mobile, presence: true
  validates :emergency_contact_mobile, format: { with: /\A\d{10}\z/, message: 'must be a 10 digit number' },
                                       allow_blank: true, if: :will_save_change_to_emergency_contact_mobile?
  validates :joining_date, presence: true
  validates :salary, presence: true, numericality: { greater_than: 0 }

  scope :active, -> { where(status: true) }
  scope :inactive, -> { where(status: false) }
  scope :by_vehicle_type, ->(type) { where(vehicle_type: type) }
  scope :by_city, ->(city) { where(city: city) }
  scope :search, ->(query) { where('first_name ILIKE ? OR last_name ILIKE ? OR email ILIKE ? OR mobile ILIKE ? OR vehicle_number ILIKE ?', "%#{query}%", "%#{query}%", "%#{query}%", "%#{query}%", "%#{query}%") }
  scope :recent, -> { order(created_at: :desc) }

  before_validation :normalize_attributes
  before_validation :set_default_status, if: :new_record?
  before_validation :generate_password, if: :new_record?

  def full_name
    "#{first_name} #{last_name}"
  end

  def display_name
    full_name
  end

  def active?
    status
  end

  def delivery_area_list
    return [] if delivery_areas.blank?
    delivery_areas.split(',').map(&:strip).reject(&:blank?)
  end

  def delivery_area_list=(areas)
    self.delivery_areas = areas.reject(&:blank?).join(', ')
  end

  def vehicle_info
    "#{vehicle_type&.humanize || 'N/A'} - #{vehicle_number}"
  end

  def contact_info
    "#{mobile} | #{email}"
  end

  def formatted_salary
    "₹#{salary&.to_i&.to_s&.reverse&.gsub(/(\d{3})(?=\d)/, '\\1,')&.reverse}"
  end

  def status_badge_class
    active? ? 'success' : 'secondary'
  end

  def status_text
    active? ? 'Active' : 'Inactive'
  end

  def years_of_service
    return 0 unless joining_date
    ((Date.current - joining_date) / 365.25).to_i
  end

  # The User row created with this delivery person (matched by email).
  def login_user
    User.find_by(email: email_in_database || email, user_type: 'delivery_person') if email.present?
  end

  # Login accepts the password of either record.
  def login_password?(password)
    (password_digest.present? && authenticate(password).present?) || login_user&.valid_password?(password) || false
  end

  def change_login_password!(password)
    user = login_user
    transaction do
      self.password = password
      self.auto_generated_password = password # readable copy on the admin page
      save!(validate: false)
      if user
        user.password = user.password_confirmation = password
        user.save!(validate: false)
      end
    end
  end

  # Profile edit from the mobile app. Blank values are ignored, and only the
  # fields sent are validated, so gaps in older records don't block the edit.
  # Returns the error messages ([] = saved).
  def update_own_profile(attrs)
    attrs = attrs.to_h.symbolize_keys.compact_blank
    full = attrs.delete(:full_name).to_s.split
    if full.any?
      attrs[:first_name] ||= full.first
      attrs[:last_name] ||= full.drop(1).join(' ').presence || last_name
    end
    number = attrs.delete(:emergency_contact_number)
    attrs[:emergency_contact_mobile] ||= number if number
    if attrs[:vehicle_type] && !self.class.vehicle_types.key?(attrs[:vehicle_type].to_s)
      return ["Vehicle type must be one of #{self.class.vehicle_types.keys.join(', ')}"]
    end
    return ['Nothing to update'] if attrs.empty?

    user = login_user
    assign_attributes(attrs)
    valid?
    if user && will_save_change_to_email? && User.where('LOWER(email) = ?', email).where.not(id: user.id).exists?
      errors.add(:email, 'has already been taken')
    end
    # users.mobile has a unique index
    if user && will_save_change_to_mobile? && User.where(mobile: mobile).where.not(id: user.id).exists?
      errors.add(:mobile, 'has already been taken')
    end
    messages = errors.select { |e| attrs.key?(e.attribute) }.map(&:full_message).uniq
    return messages if messages.any?

    transaction do
      save!(validate: false)
      if user
        user.assign_attributes(slice(:first_name, :last_name, :email, :mobile, :address, :city, :state, :pincode))
        user.save!(validate: false)
      end
    end
    []
  end

  private

  def normalize_attributes
    self.email = email&.downcase&.strip
    self.mobile = normalize_mobile_number(mobile)
    self.emergency_contact_mobile = normalize_mobile_number(emergency_contact_mobile)
    self.vehicle_number = vehicle_number&.upcase&.strip
    self.license_number = license_number&.upcase&.strip
    self.first_name = first_name&.strip&.titleize
    self.last_name = last_name&.strip&.titleize
    self.city = city&.strip&.titleize
    self.state = state&.strip&.titleize
  end

  def set_default_status
    self.status = true if status.nil?
  end

  def generate_password
    return if password.present?

    self.auto_generated_password = DEFAULT_LOGIN_PASSWORD
    self.password = DEFAULT_LOGIN_PASSWORD
    self.password_confirmation = DEFAULT_LOGIN_PASSWORD
  end

  # Digits only, without a leading 0 / 91 / 091 / 0091:
  # "09190939393" and "+91 91909 39393" both become "9190939393".
  def normalize_mobile_number(number)
    return nil if number.blank?

    number.to_s.gsub(/\D/, '').sub(/\A(?:0{0,2}91|0)(?=\d{10}\z)/, '')
  end
end
