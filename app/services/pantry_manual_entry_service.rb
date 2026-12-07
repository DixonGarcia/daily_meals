# Atomically adds an existing catalog ingredient or creates/reuses a new ingredient
# and updates its household pantry stock status and optional fresh quantity.
class PantryManualEntryService
  # Raised when manual pantry entry input fails domain validation.
  class ValidationError < StandardError; end

  # Permitted manual entry modes.
  ALLOWED_MODES = %w[existing new].freeze

  # Stock statuses permitted when manually adding an ingredient to the pantry.
  ALLOWED_STATUSES = %w[in_stock low].freeze

  # Initializes a manual pantry entry operation.
  #
  # @param mode [String] Entry mode ("existing" or "new").
  # @param ingredient_id [Integer, String, nil] Catalog ingredient ID when mode is "existing".
  # @param name [String, nil] Ingredient name when mode is "new".
  # @param supermarket_section [String, nil] Canonical supermarket section when mode is "new".
  # @param pantry_staple [Boolean, String, nil] Whether a new ingredient is a pantry staple.
  # @param stock_status [String] Initial stock status ("in_stock" or "low").
  # @param stock_quantity [String, nil] Optional Spanish quantity for fresh (non-staple) ingredients.
  def initialize(mode:, stock_status:, ingredient_id: nil, name: nil, supermarket_section: nil, pantry_staple: false, stock_quantity: nil)
    @mode = mode.to_s.strip
    @ingredient_id = ingredient_id
    @name = name.to_s.strip
    @supermarket_section = supermarket_section.to_s.strip
    @pantry_staple = ActiveModel::Type::Boolean.new.cast(pantry_staple) || false
    @stock_status = stock_status.to_s.strip
    @stock_quantity = stock_quantity
  end

  # Executes the manual pantry entry inside a single database transaction.
  #
  # @return [Ingredient] The created or updated ingredient record.
  # @raise [PantryManualEntryService::ValidationError] if mode, target ingredient, section, or status is invalid.
  # @raise [ActiveRecord::RecordInvalid] if ActiveRecord validations (e.g. stock_quantity length) fail.
  def call!
    validate_mode!
    validate_status!

    ActiveRecord::Base.transaction do
      ingredient = resolve_ingredient!
      ingredient.update_stock!(status: @stock_status, quantity: @stock_quantity)
      ingredient
    end
  end

  private

  # Ensures the requested entry mode is explicitly supported.
  #
  # @return [void]
  # @raise [ValidationError]
  def validate_mode!
    return if ALLOWED_MODES.include?(@mode)

    raise ValidationError, I18n.t("pantry.manual_entry.invalid_mode")
  end

  # Ensures the requested stock status is allowed for active pantry entries.
  #
  # @return [void]
  # @raise [ValidationError]
  def validate_status!
    return if ALLOWED_STATUSES.include?(@stock_status)

    raise ValidationError, I18n.t("pantry.manual_entry.invalid_status")
  end

  # Resolves an existing catalog ingredient or creates/reuses one case-insensitively.
  #
  # @return [Ingredient]
  # @raise [ValidationError]
  def resolve_ingredient!
    if @mode == "new"
      find_or_create_new_ingredient!
    else
      find_existing_ingredient!
    end
  end

  # Finds an existing catalog ingredient by ID.
  #
  # @return [Ingredient]
  # @raise [ValidationError]
  def find_existing_ingredient!
    ingredient = Ingredient.find_by(id: @ingredient_id)
    return ingredient if ingredient

    raise ValidationError, I18n.t("pantry.manual_entry.ingredient_required")
  end

  # Finds an existing ingredient case-insensitively by name, or creates a new one with strict section validation.
  #
  # @return [Ingredient]
  # @raise [ValidationError]
  def find_or_create_new_ingredient!
    raise ValidationError, I18n.t("pantry.manual_entry.name_required") if @name.blank?
    raise ValidationError, I18n.t("pantry.manual_entry.invalid_section") unless Ingredient::SECTIONS.include?(@supermarket_section)

    existing = Ingredient.where("LOWER(name) = ?", @name.downcase).first
    return existing if existing

    ActiveRecord::Base.transaction(requires_new: true) do
      Ingredient.create!(
        name: @name,
        supermarket_section: @supermarket_section,
        pantry_staple: @pantry_staple
      )
    end
  rescue ActiveRecord::RecordNotUnique
    Ingredient.where("LOWER(name) = ?", @name.downcase).first!
  end
end
