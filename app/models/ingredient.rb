# Represents an ingredient used in dishes.
# Ingredients are categorized by their supermarket section for shopping list consolidation
# and track household pantry/fridge stock availability.
#
# @attr [String] name Name of the ingredient (must be unique).
# @attr [String] supermarket_section The supermarket aisle/section where this ingredient is found.
# @attr [Boolean] pantry_staple Whether this ingredient is a dry/long-life pantry staple bought biweekly or monthly.
# @attr [String] stock_status Current household availability ("out_of_stock", "low", or "in_stock").
# @attr [String, nil] stock_quantity Optional human-readable Spanish quantity on hand for perishables.
# @attr [ActiveSupport::TimeWithZone, nil] stock_updated_at Timestamp of the last explicit stock update.
class Ingredient < ApplicationRecord
  # Allowed supermarket sections ordered by practical Venezuelan market stops.
  SECTIONS = [
    "Verdulería",
    "Carnicería",
    "Charcutería",
    "Lácteos",
    "Panadería",
    "Víveres",
    "Despensa",
    "Congelados",
    "Bebidas",
    "Limpieza",
    "Otros"
  ].freeze

  # Allowed household stock statuses.
  STOCK_STATUSES = %w[out_of_stock low in_stock].freeze

  # Number of days after which a fresh/perishable item in stock is flagged as potentially stale.
  STALE_PERISHABLE_DAYS = 7

  has_many :dish_ingredients, dependent: :destroy
  has_many :dishes, through: :dish_ingredients
  has_many :shopping_list_checkoffs, dependent: :destroy

  validates :name, presence: true, uniqueness: true
  validates :supermarket_section, presence: true, inclusion: { in: SECTIONS }
  validates :stock_status, presence: true, inclusion: { in: STOCK_STATUSES }
  validates :stock_quantity, length: { maximum: 120 }, allow_blank: true

  scope :in_pantry, -> { where(stock_status: %w[in_stock low]) }
  scope :in_stock, -> { where(stock_status: "in_stock") }
  scope :low_stock, -> { where(stock_status: "low") }
  scope :for_pantry_index, -> { in_pantry.or(where(pantry_staple: true, stock_status: "out_of_stock")) }
  scope :stale_perishables, -> {
    in_pantry.where(pantry_staple: false).where("stock_updated_at < ?", STALE_PERISHABLE_DAYS.days.ago)
  }

  # Normalizes a raw section label case-insensitively to one of Ingredient::SECTIONS.
  #
  # @param raw_section [String, nil] Raw section name.
  # @return [String] Matching canonical section or "Otros".
  def self.normalize_section(raw_section)
    cleaned = raw_section.to_s.strip
    SECTIONS.find { |section| section.casecmp?(cleaned) } || "Otros"
  end

  # Finds an existing ingredient case-insensitively by name, or creates it with a normalized section.
  #
  # @param name [String] Ingredient name.
  # @param supermarket_section [String, nil] Optional section name to normalize when creating.
  # @param pantry_staple [Boolean] Whether a newly created ingredient is a pantry staple.
  # @return [Ingredient]
  # @raise [ActiveRecord::RecordInvalid] if creation fails validation.
  def self.find_or_create_normalized!(name:, supermarket_section: nil, pantry_staple: false)
    cleaned_name = name.to_s.strip
    where("LOWER(name) = ?", cleaned_name.downcase).first ||
      create!(
        name: cleaned_name,
        supermarket_section: normalize_section(supermarket_section),
        pantry_staple: pantry_staple
      )
  end

  # Checks whether this ingredient is currently in stock at home.
  #
  # @return [Boolean]
  def in_stock?
    stock_status == "in_stock"
  end

  # Checks whether this ingredient is running low at home.
  #
  # @return [Boolean]
  def low_stock?
    stock_status == "low"
  end

  # Checks whether this ingredient is out of stock at home.
  #
  # @return [Boolean]
  def out_of_stock?
    stock_status == "out_of_stock"
  end

  # Checks whether this ingredient is available at home (either in stock or running low).
  #
  # @return [Boolean]
  def available_at_home?
    in_stock? || low_stock?
  end

  # Checks whether this non-staple ingredient has been in stock longer than STALE_PERISHABLE_DAYS.
  #
  # @return [Boolean]
  def stale_perishable?
    !pantry_staple? &&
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

  # Updates household stock status, optional quantity (cleared for out_of_stock or pantry staples),
  # and stamps stock_updated_at in Caracas time zone.
  #
  # @param status [String] Target stock status ("in_stock", "low", or "out_of_stock").
  # @param quantity [String, nil, Symbol] Pass :keep to preserve existing quantity, or a String/nil to set.
  # @return [Boolean]
  # @raise [ActiveRecord::RecordInvalid] if status or quantity fails validation.
  def update_stock!(status:, quantity: :keep)
    normalized_status = status.to_s.strip
    resolved_quantity = if normalized_status == "out_of_stock" || pantry_staple?
                          nil
    elsif quantity == :keep
                          stock_quantity
    else
                          quantity.to_s.strip.presence
    end

    update!(
      stock_status: normalized_status,
      stock_quantity: resolved_quantity,
      stock_updated_at: Time.current
    )
  end

  # Restores an exact previous stock snapshot (status, quantity, and timestamp) during 1-tap undo.
  #
  # @param status [String] Previous stock status ("in_stock", "low", or "out_of_stock").
  # @param quantity [String, nil] Previous stock quantity (cleared for out_of_stock or pantry staples).
  # @param updated_at [ActiveSupport::TimeWithZone, Time, String, nil] Previous stock_updated_at timestamp.
  # @return [Boolean]
  # @raise [ActiveRecord::RecordInvalid] if status or quantity fails validation.
  def restore_stock!(status:, quantity:, updated_at:)
    normalized_status = status.to_s.strip
    resolved_quantity = if normalized_status == "out_of_stock" || pantry_staple?
                          nil
    else
                          quantity.to_s.strip.presence
    end
    resolved_updated_at = case updated_at
    when String
                            updated_at.strip.present? ? Time.zone.parse(updated_at) : nil
    else
                            updated_at
    end

    update!(
      stock_status: normalized_status,
      stock_quantity: resolved_quantity,
      stock_updated_at: resolved_updated_at
    )
  end
end
