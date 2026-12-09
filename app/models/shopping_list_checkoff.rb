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

  # Returns both the serialized check-off map and deterministic weak HTTP ETag in a single query,
  # avoiding race windows between loading rows and computing the ETag.
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @return [Hash] Hash with :checkoffs (Hash) and :etag (String).
  def self.snapshot_for_week(week_key)
    rows = for_week(week_key)
      .order(:ingredient_id)
      .pluck(:ingredient_id, :checked, :client_updated_at, :updated_at)

    checkoffs = {}
    checked_count = 0
    max_updated_at = nil
    max_client_updated_at = nil

    rows.each do |ingredient_id, checked, client_updated_at, updated_at|
      is_checked = checked ? true : false
      checked_count += 1 if is_checked
      max_updated_at = updated_at if updated_at && (max_updated_at.nil? || updated_at > max_updated_at)
      if client_updated_at && (max_client_updated_at.nil? || client_updated_at > max_client_updated_at)
        max_client_updated_at = client_updated_at
      end

      checkoffs["ing-#{ingredient_id}"] = {
        checked: is_checked,
        client_updated_at: client_updated_at.utc.iso8601(3)
      }
    end

    etag_key = build_etag_key(
      week_key: week_key,
      count: rows.size,
      checked_count: checked_count,
      max_updated_at: max_updated_at,
      max_client_updated_at: max_client_updated_at
    )

    {
      checkoffs: checkoffs,
      etag: format_weak_etag(etag_key)
    }
  end

  # Returns the serialized check-off map for a given ISO week keyed by "ing-<ingredient_id>".
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @return [Hash<String, Hash>] Map of "ing-<id>" => { checked: Boolean, client_updated_at: String }.
  def self.serialized_for_week(week_key)
    snapshot_for_week(week_key)[:checkoffs]
  end

  # Computes a lightweight cache/ETag key for a week's check-offs without loading every row.
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @return [Array] Deterministic ETag components reflecting row counts and latest timestamps.
  def self.etag_key_for_week(week_key)
    count, checked_count, max_updated_at, max_client_updated_at = for_week(week_key)
      .pick(
        Arel.sql("COUNT(*)"),
        Arel.sql("COUNT(*) FILTER (WHERE checked)"),
        Arel.sql("MAX(updated_at)"),
        Arel.sql("MAX(client_updated_at)")
      )

    build_etag_key(
      week_key: week_key,
      count: count.to_i,
      checked_count: checked_count.to_i,
      max_updated_at: max_updated_at,
      max_client_updated_at: max_client_updated_at
    )
  end

  # Computes a deterministic weak HTTP ETag string for a week's check-offs.
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @return [String] Weak ETag header value (e.g. 'W/"a1b2c3..."').
  def self.etag_for_week(week_key)
    format_weak_etag(etag_key_for_week(week_key))
  end

  def self.build_etag_key(week_key:, count:, checked_count:, max_updated_at:, max_client_updated_at:)
    [
      "shopping_list_checkoffs",
      week_key.to_s,
      count,
      checked_count,
      max_updated_at&.utc&.iso8601(6),
      max_client_updated_at&.utc&.iso8601(6)
    ]
  end
  private_class_method :build_etag_key

  def self.format_weak_etag(etag_key)
    digest = Digest::SHA256.hexdigest(etag_key.to_json).slice(0, 32)
    %(W/"#{digest}")
  end
  private_class_method :format_weak_etag

  private

  # Ensures week_key is a real ISO-8601 week key according to PlanningWeek.parse_strict.
  #
  # @return [void]
  def week_key_must_be_valid_iso_week
    return if week_key.present? && PlanningWeek.parse_strict(week_key).present?

    errors.add(:week_key, :invalid)
  end
end
