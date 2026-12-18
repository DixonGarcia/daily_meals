# Singleton record storing household-wide diet guidelines and default servings count.
# Injected automatically into Gemini AI Copilot prompts and used as the default
# multiplier on the shopping list when no device cookie overrides it.
#
# @attr [Integer] servings_multiplier Default number of household servings (1..10).
# @attr [String] diet_guidelines Free-text Spanish rules describing the household diet,
#   meal-prep preferences, local ingredients, and baby-friendly cooking notes.
# @attr [Boolean] auto_plan_enabled Whether the Friday scheduled weekly planner job is active.
# @attr [Boolean] pantry_auto_apply_enabled Whether high-confidence pantry chat updates for existing catalog ingredients auto-apply immediately.
class HouseholdSetting < ApplicationRecord
  # Default number of servings for a couple household.
  DEFAULT_SERVINGS = 2
  # Minimum allowed servings multiplier.
  MIN_SERVINGS = 1
  # Maximum allowed servings multiplier.
  MAX_SERVINGS = 10

  # Canonical Spanish line prefixes written to diet_guidelines for accepted chat suggestions.
  PROFILE_SUGGESTION_PREFIXES = {
    "allergy" => "Alergia:",
    "dislike" => "No nos gusta:",
    "preparation" => "Preparación:"
  }.freeze

  # Supported lasting diet preference kinds detected in AI chat.
  PROFILE_SUGGESTION_KINDS = PROFILE_SUGGESTION_PREFIXES.keys.freeze

  validates :servings_multiplier,
            presence: true,
            numericality: {
              only_integer: true,
              greater_than_or_equal_to: MIN_SERVINGS,
              less_than_or_equal_to: MAX_SERVINGS
            }
  validates :auto_plan_enabled, inclusion: { in: [ true, false ] }
  validates :pantry_auto_apply_enabled, inclusion: { in: [ true, false ] }

  # Returns the singleton HouseholdSetting record, creating it with sensible defaults if absent.
  #
  # @return [HouseholdSetting]
  def self.current
    first || create!(servings_multiplier: DEFAULT_SERVINGS, diet_guidelines: "")
  end

  # Returns the persisted HouseholdSetting or an unsaved default instance without writing to the database.
  # Suitable for public read-only guest requests.
  #
  # @return [HouseholdSetting]
  def self.current_or_default
    first || new(servings_multiplier: DEFAULT_SERVINGS, diet_guidelines: "")
  end

  # Formats a lasting diet preference with its canonical Spanish prefix.
  #
  # @param kind [String] One of PROFILE_SUGGESTION_KINDS.
  # @param text [String] Cleaned Spanish preference text without prefix.
  # @return [String]
  def self.format_diet_guideline(kind:, text:)
    prefix = PROFILE_SUGGESTION_PREFIXES.fetch(kind.to_s)
    cleaned = text.to_s.gsub(/\s+/, " ").strip
    "#{prefix} #{cleaned}"
  end

  # Returns true when household diet guidelines have been configured.
  #
  # @return [Boolean]
  def guidelines_present?
    diet_guidelines.present?
  end

  # Returns non-blank trimmed lines from diet_guidelines.
  #
  # @return [Array<String>]
  def diet_guideline_lines
    diet_guidelines.to_s.lines.map(&:strip).reject(&:blank?)
  end

  # Checks whether an equivalent diet preference line already exists in diet_guidelines
  # (case-insensitive and accent-insensitive). For allergies, also matches individual terms
  # inside comma- or conjunction-separated `Alergia:` lines.
  #
  # @param kind [String] One of PROFILE_SUGGESTION_KINDS.
  # @param text [String] Preference text without prefix.
  # @return [Boolean]
  def includes_guideline?(kind:, text:)
    cleaned = text.to_s.gsub(/\s+/, " ").strip
    formatted = self.class.format_diet_guideline(kind: kind, text: cleaned)
    target_formatted = normalize_guideline_key(formatted)
    target_text = normalize_guideline_key(cleaned)
    return true if target_text.blank?

    line_match = diet_guideline_lines.any? do |line|
      normalized_line = normalize_guideline_key(line)
      normalized_line == target_formatted || normalized_line == target_text
    end
    return true if line_match

    if kind.to_s == "allergy"
      return AllergenGuard.new(diet_guidelines: diet_guidelines).covers_all_allergens?(cleaned)
    end

    false
  end

  # Appends a clean prefixed preference line to diet_guidelines idempotently and saves.
  #
  # @param kind [String] One of PROFILE_SUGGESTION_KINDS.
  # @param text [String] Preference text without prefix.
  # @return [Boolean] true when a new line was appended, false when already present.
  def append_diet_guideline!(kind:, text:)
    cleaned = text.to_s.gsub(/\s+/, " ").strip
    raise ArgumentError, "text cannot be blank" if cleaned.blank?
    return false if includes_guideline?(kind: kind, text: cleaned)

    line = self.class.format_diet_guideline(kind: kind, text: cleaned)
    existing = diet_guidelines.to_s.strip
    self.diet_guidelines = existing.empty? ? line : "#{existing}\n#{line}"
    save!
    true
  end

  private

  # Normalizes a guideline string for accent-insensitive, case-insensitive comparison.
  #
  # @param value [String]
  # @return [String]
  def normalize_guideline_key(value)
    I18n.transliterate(value.to_s).downcase.gsub(/\s+/, " ").strip
  end
end
