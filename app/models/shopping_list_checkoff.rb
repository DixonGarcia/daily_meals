# Persists the check-off state of an ingredient for a specific ISO planning week
# so household devices stay synchronized via Last-Write-Wins (LWW) timestamps.
#
# @attr [String] week_key Canonical ISO week key (e.g. "2026-W50").
# @attr [Integer] ingredient_id Referenced catalog ingredient ID.
# @attr [Boolean] checked Whether the ingredient is currently checked off.
# @attr [ActiveSupport::TimeWithZone] client_updated_at LWW timestamp of the latest toggle.
class ShoppingListCheckoff < ApplicationRecord
  belongs_to :ingredient

  validates :week_key, presence: true
  validate :week_key_must_be_valid_iso_week
  validates :ingredient_id, uniqueness: { scope: :week_key }
  validates :checked, inclusion: { in: [ true, false ] }
  validates :client_updated_at, presence: true

  scope :for_week, ->(week_key) { where(week_key: week_key.to_s) }
  scope :checked_only, -> { where(checked: true) }

  # Returns the serialized check-off map for a given ISO week keyed by "ing-<ingredient_id>".
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @return [Hash<String, Hash>] Map of "ing-<id>" => { checked: Boolean, client_updated_at: String }.
  def self.serialized_for_week(week_key)
    for_week(week_key).order(:ingredient_id).each_with_object({}) do |row, map|
      map["ing-#{row.ingredient_id}"] = {
        checked: row.checked?,
        client_updated_at: row.client_updated_at.utc.iso8601(3)
      }
    end
  end

  # Computes a lightweight cache/ETag key for a week's check-offs without loading every row.
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @return [Array] Deterministic ETag components reflecting row count and latest timestamps.
  def self.etag_key_for_week(week_key)
    count, max_updated_at, max_client_updated_at = for_week(week_key)
      .pick(Arel.sql("COUNT(*)"), Arel.sql("MAX(updated_at)"), Arel.sql("MAX(client_updated_at)"))

    [
      "shopping_list_checkoffs",
      week_key.to_s,
      count.to_i,
      max_updated_at&.utc&.iso8601(6),
      max_client_updated_at&.utc&.iso8601(6)
    ]
  end

  # Computes a deterministic weak HTTP ETag string for a week's check-offs.
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @return [String] Weak ETag header value (e.g. 'W/"a1b2c3..."').
  def self.etag_for_week(week_key)
    digest = Digest::SHA256.hexdigest(etag_key_for_week(week_key).to_json).slice(0, 32)
    %(W/"#{digest}")
  end

  private

  # Ensures week_key is a real ISO-8601 week key according to PlanningWeek.parse_strict.
  #
  # @return [void]
  def week_key_must_be_valid_iso_week
    return if week_key.present? && PlanningWeek.parse_strict(week_key).present?

    errors.add(:week_key, :invalid)
  end
end
