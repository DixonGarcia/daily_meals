# Represents a non-catalog fridge item, cooked leftover, or prepared food (e.g., "Sobras de pasta",
# "Salsa preparada") tracked separately from reusable catalog Ingredient records so `/dishes/new`
# dropdowns stay clean while still participating in pantry inventory, stale alerts, and AI planning.
#
# @attr [String] name Spanish name of the leftover or ad-hoc fridge item (case-insensitively unique).
# @attr [String] stock_status Household availability ("out_of_stock", "low", or "in_stock").
# @attr [String, nil] stock_quantity Optional human-readable Spanish quantity (e.g., "2 porciones").
# @attr [String, nil] notes Optional short Spanish note (e.g., "Hecha ayer", "Tupper azul").
# @attr [ActiveSupport::TimeWithZone, nil] stock_updated_at Timestamp of the last stock update in Caracas time zone.
class PantryItem < ApplicationRecord
  # Allowed household stock statuses (matches Ingredient::STOCK_STATUSES).
  STOCK_STATUSES = Ingredient::STOCK_STATUSES

  # Number of days after which an active leftover/ad-hoc item is flagged as potentially stale.
  STALE_PERISHABLE_DAYS = Ingredient::STALE_PERISHABLE_DAYS

  before_validation :normalize_fields
  before_validation :ensure_stock_updated_at, on: :create

  validates :name, presence: true, length: { maximum: 120 }, uniqueness: { case_sensitive: false }
  validates :stock_status, presence: true, inclusion: { in: STOCK_STATUSES }
  validates :stock_quantity, length: { maximum: 120 }, allow_blank: true
  validates :notes, length: { maximum: 250 }, allow_blank: true

  scope :in_pantry, -> { where(stock_status: %w[in_stock low]) }
  scope :in_stock, -> { where(stock_status: "in_stock") }
  scope :low_stock, -> { where(stock_status: "low") }
  scope :stale_perishables, -> {
    in_pantry.where("stock_updated_at < ?", STALE_PERISHABLE_DAYS.days.ago)
  }
  scope :ordered_for_pantry, -> {
    order(Arel.sql("COALESCE(stock_updated_at, created_at) ASC, LOWER(name) ASC"))
  }

  # Finds an existing PantryItem case-insensitively by name, or creates a new one atomically.
  #
  # @param name [String] Item name in Spanish.
  # @param stock_status [String] Initial stock status when creating ("in_stock", "low", or "out_of_stock").
  # @param stock_quantity [String, nil] Optional Spanish quantity when creating.
  # @param notes [String, nil] Optional Spanish notes when creating.
  # @return [PantryItem]
  # @raise [ActiveRecord::RecordInvalid] if creation fails validation.
  def self.find_or_create_normalized!(name:, stock_status: "in_stock", stock_quantity: nil, notes: nil)
    cleaned_name = name.to_s.strip
    existing = where("LOWER(name) = ?", cleaned_name.downcase).first
    return existing if existing

    ActiveRecord::Base.transaction(requires_new: true) do
      create!(
        name: cleaned_name,
        stock_status: stock_status,
        stock_quantity: stock_quantity,
        notes: notes
      )
    end
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    found = where("LOWER(name) = ?", cleaned_name.downcase).first
    return found if found

    raise
  end

  # Checks whether this ad-hoc item is currently in stock at home.
  #
  # @return [Boolean]
  def in_stock?
    stock_status == "in_stock"
  end

  # Checks whether this ad-hoc item is running low at home.
  #
  # @return [Boolean]
  def low_stock?
    stock_status == "low"
  end

  # Checks whether this ad-hoc item is out of stock / finished.
  #
  # @return [Boolean]
  def out_of_stock?
    stock_status == "out_of_stock"
  end

  # Checks whether this ad-hoc item is currently available at home (in_stock or low).
  #
  # @return [Boolean]
  def available_at_home?
    in_stock? || low_stock?
  end

  # Checks whether this active ad-hoc item has been in the fridge longer than STALE_PERISHABLE_DAYS (7 days).
  #
  # @return [Boolean]
  def stale_perishable?
    available_at_home? &&
      stock_updated_at.present? &&
      stock_updated_at < STALE_PERISHABLE_DAYS.days.ago
  end

  # Computes whole days elapsed since stock_updated_at in Caracas time zone.
  #
  # @return [Integer, nil]
  def stock_age_days
    return nil if stock_updated_at.blank?

    [ ((Time.current - stock_updated_at) / 1.day).floor, 0 ].max
  end

  # Updates stock status, optional quantity and notes (preserving omitted fields),
  # clears quantity when marked out_of_stock, and stamps stock_updated_at in Caracas time zone.
  #
  # @param status [String] Target stock status ("in_stock", "low", or "out_of_stock").
  # @param quantity [String, nil, Symbol] Pass :keep to preserve existing quantity, or a String/nil to set.
  # @param notes [String, nil, Symbol] Pass :keep to preserve existing notes, or a String/nil to set.
  # @return [Boolean]
  # @raise [ActiveRecord::RecordInvalid] if attributes fail validation.
  def update_stock!(status:, quantity: :keep, notes: :keep)
    normalized_status = status.to_s.strip
    resolved_quantity = if normalized_status == "out_of_stock"
                          nil
    elsif quantity == :keep
                          stock_quantity
    else
                          quantity.to_s.strip.presence
    end

    resolved_notes = notes == :keep ? self.notes : notes.to_s.strip.presence

    update!(
      stock_status: normalized_status,
      stock_quantity: resolved_quantity,
      notes: resolved_notes,
      stock_updated_at: Time.current
    )
  end

  private

  # Trims whitespace from user-provided string attributes before validation.
  #
  # @return [void]
  def normalize_fields
    self.name = name.to_s.strip if name.present?
    self.stock_quantity = stock_quantity.to_s.strip.presence
    self.notes = notes.to_s.strip.presence
  end

  # Stamps stock_updated_at on creation when the item starts available at home.
  #
  # @return [void]
  def ensure_stock_updated_at
    self.stock_updated_at ||= Time.current if available_at_home?
  end
end
