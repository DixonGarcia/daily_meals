# Applies batches of shopping list check-off toggles to PostgreSQL using
# Last-Write-Wins (LWW) conflict resolution per (week_key, ingredient_id).
# Protects against offline clock skew, duplicate payload entries, deleted ingredients,
# and concurrent multi-device inserts.
class ShoppingListCheckoffSyncService
  # Raised when the sync request contains an invalid week key or exceeds payload limits.
  class ValidationError < StandardError; end

  # Maximum number of check-off changes accepted in a single sync request.
  MAX_CHANGES_PER_SYNC = 200

  # Maximum allowed future clock skew for client_updated_at before clamping to server Time.current.
  MAX_FUTURE_SKEW = 5.minutes

  # Initializes the sync service for a target ISO planning week and list of changes.
  #
  # @param week_key [String] Canonical ISO week key (e.g. "2026-W50").
  # @param changes [Array<Hash>] Incoming check-off mutations ({ ingredient_id:, checked:, client_updated_at: }).
  def initialize(week_key:, changes:)
    @raw_week_key = week_key
    @raw_changes = changes
  end

  # Validates inputs, applies LWW mutations atomically, and returns the canonical week state.
  #
  # @return [Hash] Sync summary containing :week_key, :applied_count, :stale_count, :checkoffs, :server_time, :etag.
  # @raise [ValidationError] if week_key is invalid or changes exceed MAX_CHANGES_PER_SYNC.
  def call!
    week = PlanningWeek.parse_strict(@raw_week_key)
    raise ValidationError, I18n.t("shopping_lists.sync.invalid_week") unless week

    change_list = Array(@raw_changes)
    if change_list.size > MAX_CHANGES_PER_SYNC
      raise ValidationError, I18n.t("shopping_lists.sync.too_many_changes", max: MAX_CHANGES_PER_SYNC)
    end

    deduped = deduplicate_changes(change_list)
    valid_ingredient_ids = deduped.empty? ? [] : Ingredient.where(id: deduped.keys).pluck(:id)
    valid_changes = valid_ingredient_ids.sort.map { |id| [ id, deduped[id] ] }

    applied_count = 0
    stale_count = 0

    if valid_changes.any?
      ActiveRecord::Base.transaction do
        existing_by_id = ShoppingListCheckoff
          .for_week(week.key)
          .where(ingredient_id: valid_ingredient_ids)
          .order(:ingredient_id)
          .lock
          .index_by(&:ingredient_id)

        valid_changes.each do |ingredient_id, entry|
          applied = upsert_checkoff!(
            week_key: week.key,
            ingredient_id: ingredient_id,
            existing: existing_by_id[ingredient_id],
            checked: entry[:checked],
            client_updated_at: entry[:client_updated_at]
          )
          applied ? applied_count += 1 : stale_count += 1
        end
      end
    end

    snapshot = ShoppingListCheckoff.snapshot_for_week(week.key)

    {
      week_key: week.key,
      applied_count: applied_count,
      stale_count: stale_count,
      checkoffs: snapshot[:checkoffs],
      server_time: Time.current.utc.iso8601(3),
      etag: snapshot[:etag]
    }
  end

  private

  # Deduplicates incoming changes per ingredient_id, keeping the latest client_updated_at.
  #
  # @param change_list [Array<Hash, ActionController::Parameters>]
  # @return [Hash<Integer, Hash>] Map of ingredient_id => { checked: Boolean, client_updated_at: Time }.
  def deduplicate_changes(change_list)
    change_list.each_with_object({}) do |raw, map|
      next unless raw.is_a?(Hash) || raw.is_a?(ActionController::Parameters)

      ingredient_id = (raw[:ingredient_id] || raw["ingredient_id"]).to_i
      next unless ingredient_id.positive?

      checked_raw = raw.key?(:checked) ? raw[:checked] : raw["checked"]
      checked = ActiveModel::Type::Boolean.new.cast(checked_raw)
      next if checked.nil?

      ts_raw = raw[:client_updated_at] || raw["client_updated_at"]
      client_updated_at = parse_and_clamp_timestamp(ts_raw)

      previous = map[ingredient_id]
      if previous.nil? || client_updated_at >= previous[:client_updated_at]
        map[ingredient_id] = { checked: checked, client_updated_at: client_updated_at }
      end
    end
  end

  # Parses an ISO-8601 timestamp and clamps far-future values to server Time.current.
  #
  # @param raw_ts [String, Time, nil]
  # @return [Time]
  def parse_and_clamp_timestamp(raw_ts)
    now = Time.current
    parsed = if raw_ts.is_a?(Time) || raw_ts.is_a?(ActiveSupport::TimeWithZone)
               raw_ts
    elsif raw_ts.present?
               Time.iso8601(raw_ts.to_s.strip)
    end
    parsed ||= now
    parsed > (now + MAX_FUTURE_SKEW) ? now : parsed
  rescue ArgumentError, TypeError
    now
  end

  # Applies a single LWW upsert, retrying safely if a concurrent insert wins the race
  # or ignoring the change if the referenced ingredient was deleted concurrently.
  #
  # @param week_key [String]
  # @param ingredient_id [Integer]
  # @param existing [ShoppingListCheckoff, nil]
  # @param checked [Boolean]
  # @param client_updated_at [Time]
  # @return [Boolean] true if applied, false if rejected as stale or ingredient disappeared.
  def upsert_checkoff!(week_key:, ingredient_id:, existing:, checked:, client_updated_at:)
    if existing
      return false if client_updated_at < existing.client_updated_at

      existing.update!(checked: checked, client_updated_at: client_updated_at)
      return true
    end

    ActiveRecord::Base.transaction(requires_new: true) do
      ShoppingListCheckoff.create!(
        week_key: week_key,
        ingredient_id: ingredient_id,
        checked: checked,
        client_updated_at: client_updated_at
      )
    end
    true
  rescue ActiveRecord::RecordNotUnique
    resolve_raced_upsert!(
      week_key: week_key,
      ingredient_id: ingredient_id,
      checked: checked,
      client_updated_at: client_updated_at
    )
  rescue ActiveRecord::RecordInvalid => e
    if e.record.errors.of_kind?(:ingredient_id, :taken)
      resolve_raced_upsert!(
        week_key: week_key,
        ingredient_id: ingredient_id,
        checked: checked,
        client_updated_at: client_updated_at
      )
    elsif e.record.errors.of_kind?(:ingredient, :blank) || e.record.errors.of_kind?(:ingredient, :required)
      false
    else
      raise
    end
  rescue ActiveRecord::InvalidForeignKey
    false
  end

  # Locks and applies LWW semantics on a row inserted concurrently by another device.
  #
  # @param week_key [String]
  # @param ingredient_id [Integer]
  # @param checked [Boolean]
  # @param client_updated_at [Time]
  # @return [Boolean]
  def resolve_raced_upsert!(week_key:, ingredient_id:, checked:, client_updated_at:)
    raced = ShoppingListCheckoff.lock.find_by(week_key: week_key, ingredient_id: ingredient_id)
    return false unless raced
    return false if client_updated_at < raced.client_updated_at

    raced.update!(checked: checked, client_updated_at: client_updated_at)
    true
  end
end
