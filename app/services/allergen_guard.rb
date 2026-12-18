# Deterministic guard enforcing strict allergy rules stored in HouseholdSetting#diet_guidelines.
# Extracts allergen terms from `Alergia:` / `Alergias:` lines and blocks any catalog or proposed
# new dish whose name or ingredients match a saved allergen (accent-insensitive, Spanish plural-aware).
class AllergenGuard
  ALLERGY_LINE_REGEX = /\A\s*alergias?\s*:\s*(.+)\z/i
  ALLERGEN_SPLIT_REGEX = /[,;]+|\s+(?:y|e)\s+/i
  LEADING_ARTICLE_REGEX = /\A(?:al|a\s+los|a\s+las|a\s+la|del|de\s+los|de\s+las|de\s+la|de|el|la|los|las)\s+/i
  TRAILING_PUNCT_REGEX = /[\s.,;:!?)]+\z/

  # Parses individual cleaned allergen terms from a Spanish allergy list string
  # (e.g. "al camarón, maní y nueces" -> ["camarón", "maní", "nueces"]).
  #
  # @param raw_body [String]
  # @return [Array<String>]
  def self.parse_terms(raw_body)
    return [] if raw_body.blank?

    seen = Set.new
    terms = []

    raw_body.to_s.split(ALLERGEN_SPLIT_REGEX).each do |segment|
      cleaned = segment.strip.sub(/\A[(]+/, "").sub(LEADING_ARTICLE_REGEX, "").sub(TRAILING_PUNCT_REGEX, "").strip
      next if cleaned.length < 3

      key = I18n.transliterate(cleaned).downcase.gsub(/[^a-z0-9\s]/, " ").gsub(/\s+/, " ").strip
      next if key.blank? || seen.include?(key)

      seen << key
      terms << cleaned
    end

    terms
  end

  # Initializes the guard from explicit diet_guidelines text or the current HouseholdSetting.
  #
  # @param diet_guidelines [String, nil]
  def initialize(diet_guidelines: nil)
    @diet_guidelines = if diet_guidelines.nil?
                         HouseholdSetting.current_or_default.diet_guidelines.to_s
    else
                         diet_guidelines.to_s
    end
  end

  # Returns the list of saved allergen display terms parsed from `Alergia:` lines.
  #
  # @return [Array<String>]
  def allergens
    @allergens ||= extract_allergens(@diet_guidelines)
  end

  # Returns true when at least one allergy rule is active.
  #
  # @return [Boolean]
  def allergens?
    allergens.any?
  end

  # Checks whether a persisted catalog Dish (name or any ingredient) contains a saved allergen.
  #
  # @param dish [Dish]
  # @return [Boolean]
  def violates_dish?(dish)
    matching_allergens_for_dish(dish).any?
  end

  # Returns matching allergen terms for a persisted catalog Dish.
  #
  # @param dish [Dish]
  # @return [Array<String>]
  def matching_allergens_for_dish(dish)
    return [] unless allergens? && dish

    ingredient_names = dish.dish_ingredients.filter_map { |di| di.ingredient&.name }
    searchable = ([ dish.name ] + ingredient_names).join(" ")
    matching_allergens_for_text(searchable)
  end

  # Checks whether a proposed new dish hash (name or any ingredient) contains a saved allergen.
  #
  # @param dish_hash [Hash]
  # @return [Boolean]
  def violates_new_dish?(dish_hash)
    matching_allergens_for_new_dish(dish_hash).any?
  end

  # Returns matching allergen terms for a proposed new dish hash.
  #
  # @param dish_hash [Hash]
  # @return [Array<String>]
  def matching_allergens_for_new_dish(dish_hash)
    return [] unless allergens? && dish_hash.is_a?(Hash)

    d = dish_hash.stringify_keys
    ingredients = Array(d["ingredients"]).filter_map do |ing|
      next unless ing.is_a?(Hash)

      (ing["name"] || ing[:name]).to_s.strip.presence
    end
    searchable = ([ d["name"].to_s ] + ingredients).join(" ")
    matching_allergens_for_text(searchable)
  end

  # Returns saved allergen display terms matched in arbitrary Spanish text.
  #
  # @param text [String]
  # @return [Array<String>]
  def matching_allergens_for_text(text)
    return [] unless allergens? && text.present?

    normalized_text = normalize_text(text)
    text_tokens = tokenize(normalized_text)
    return [] if text_tokens.empty?

    allergens.select do |term|
      matches_term?(normalized_text, text_tokens, term)
    end
  end

  # Returns true when every allergen term parsed from raw_text is already covered by saved allergies.
  #
  # @param raw_text [String]
  # @return [Boolean]
  def covers_all_allergens?(raw_text)
    return false unless allergens?

    candidate_terms = self.class.parse_terms(raw_text)
    return false if candidate_terms.empty?

    candidate_terms.all? { |term| matching_allergens_for_text(term).any? }
  end

  # Filters a chat turn's proposed_changes and new_dishes, removing any dish or slot
  # that contains a saved allergen while preserving exception slots and safe dishes.
  #
  # @param proposed_changes [Array<Hash>]
  # @param new_dishes [Array<Hash>]
  # @param dishes_by_id [Hash<Integer, Dish>, nil] Optional preloaded Dish lookup with ingredients.
  # @return [Hash] Hash with :proposed_changes, :new_dishes, :blocked_dishes, :blocked_allergens.
  def filter_proposed_turn(proposed_changes:, new_dishes:, dishes_by_id: nil)
    changes = Array(proposed_changes)
    dishes = Array(new_dishes)
    return { proposed_changes: changes, new_dishes: dishes, blocked_dishes: [], blocked_allergens: [] } unless allergens?

    blocked_dishes = []
    blocked_allergens = []
    blocked_new_dish_ids = Set.new
    blocked_new_dish_names = Set.new

    safe_new_dishes = dishes.reject do |dish_hash|
      matched = matching_allergens_for_new_dish(dish_hash)
      if matched.any?
        d = dish_hash.stringify_keys
        name = d["name"].to_s.strip
        blocked_dishes << name if name.present?
        blocked_allergens.concat(matched)
        blocked_new_dish_ids << d["id"].to_s if d["id"].present?
        blocked_new_dish_names << name.downcase if name.present?
        true
      else
        false
      end
    end

    referenced_dish_ids = changes.filter_map do |c|
      next unless c.is_a?(Hash)
      next if c["entry_type"] == "exception" || c["exception_kind"].present?

      c["dish_id"].to_i if c["dish_id"].present?
    end.uniq

    loaded_dishes = if dishes_by_id
                      dishes_by_id
    elsif referenced_dish_ids.any?
                      Dish.includes(dish_ingredients: :ingredient).where(id: referenced_dish_ids).index_by(&:id)
    else
                      {}
    end

    safe_changes = changes.reject do |change|
      next false unless change.is_a?(Hash)
      next false if change["entry_type"] == "exception" || change["exception_kind"].present?

      if change["dish_id"].present?
        dish = loaded_dishes[change["dish_id"].to_i]
        matched = dish ? matching_allergens_for_dish(dish) : []
        if matched.any?
          blocked_dishes << dish.name
          blocked_allergens.concat(matched)
          next true
        end
      else
        new_id = change["new_dish_id"].to_s
        new_name = (change["new_dish_name"].presence || change["dish_name"]).to_s.strip
        if (new_id.present? && blocked_new_dish_ids.include?(new_id)) ||
           (new_name.present? && blocked_new_dish_names.include?(new_name.downcase))
          blocked_dishes << new_name if new_name.present?
          next true
        end

        name_matches = matching_allergens_for_text(new_name)
        if name_matches.any?
          blocked_dishes << new_name if new_name.present?
          blocked_allergens.concat(name_matches)
          next true
        end
      end

      false
    end

    {
      proposed_changes: safe_changes,
      new_dishes: safe_new_dishes,
      blocked_dishes: blocked_dishes.uniq,
      blocked_allergens: blocked_allergens.uniq
    }
  end

  # Returns only catalog dishes that do not violate any saved allergy.
  #
  # @param dishes [Array<Dish>]
  # @return [Array<Dish>]
  def filter_dishes(dishes)
    return dishes unless allergens?

    dishes.reject { |dish| violates_dish?(dish) }
  end

  # Validates a collection of catalog dishes against saved allergies, returning English error strings
  # suitable for Agents::PlanValidator.
  #
  # @param dishes [Array<Dish>]
  # @return [Array<String>]
  def validate_dishes(dishes)
    return [] unless allergens?

    errors = []
    dishes.uniq(&:id).each do |dish|
      matched = matching_allergens_for_dish(dish)
      matched.each do |allergen|
        errors << "Dish '#{dish.name}' contains saved allergen '#{allergen}'."
      end
    end
    errors
  end

  private

  # Parses allergen terms from `Alergia:` / `Alergias:` lines in diet_guidelines.
  #
  # @param guidelines [String]
  # @return [Array<String>]
  def extract_allergens(guidelines)
    return [] if guidelines.blank?

    seen = Set.new
    terms = []

    guidelines.lines.each do |line|
      match = line.strip.match(ALLERGY_LINE_REGEX)
      next unless match

      self.class.parse_terms(match[1]).each do |cleaned|
        key = normalize_text(cleaned)
        next if key.blank? || seen.include?(key)

        seen << key
        terms << cleaned
      end
    end

    terms
  end

  # Checks whether a normalized text and its tokens match a given allergen term.
  #
  # @param normalized_text [String]
  # @param text_tokens [Array<String>]
  # @param term [String]
  # @return [Boolean]
  def matches_term?(normalized_text, text_tokens, term)
    term_tokens = tokenize(normalize_text(term))
    return false if term_tokens.empty?

    if term_tokens.size == 1
      target_variants = spanish_token_variants(term_tokens.first)
      return text_tokens.any? { |tok| spanish_token_variants(tok).intersect?(target_variants) }
    end

    # Multi-word allergen (e.g. "frutos secos"): require exact phrase or all significant token variants present.
    phrase = term_tokens.join(" ")
    return true if normalized_text.include?(phrase)

    text_variant_sets = text_tokens.map { |tok| spanish_token_variants(tok) }
    term_tokens.all? do |tok|
      target_variants = spanish_token_variants(tok)
      text_variant_sets.any? { |variants| variants.intersect?(target_variants) }
    end
  end

  # Normalizes Spanish text to lowercase ASCII for accent-insensitive comparison.
  #
  # @param value [String]
  # @return [String]
  def normalize_text(value)
    I18n.transliterate(value.to_s).downcase.gsub(/[^a-z0-9\s]/, " ").gsub(/\s+/, " ").strip
  end

  # Splits normalized text into individual word tokens.
  #
  # @param normalized [String]
  # @return [Array<String>]
  def tokenize(normalized)
    normalized.split(" ").reject(&:blank?)
  end

  # Returns normalized Spanish singular/base token variants for plural-aware matching
  # (e.g. camarones -> camaron, calamares -> calamar, frijoles -> frijol, nueces -> nuez,
  # tomates -> tomate, huevos -> huevo).
  #
  # @param token [String]
  # @return [Set<String>]
  def spanish_token_variants(token)
    variants = Set[token]
    return variants if token.length <= 3

    variants << "#{token[0..-4]}z" if token.end_with?("ces") && token.length > 4
    variants << token[0..-3] if token.end_with?("es") && token.length > 4
    variants << token[0..-2] if token.end_with?("s")
    variants
  end
end
