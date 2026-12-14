require "digest"

# Manages structured conversation rules (day/slot exceptions and week-wide constraints)
# persisted in AiChatSession#conversation_rules across turns and page reloads.
class ConversationRuleManager
  RULE_KINDS = %w[day_exception week_constraint].freeze
  EXCEPTION_SLOTS = %w[all_day lunch dinner].freeze
  MAX_RULES_PER_SESSION = 20
  MAX_LABEL_LENGTH = MealPlan::MAX_EXCEPTION_LABEL_LENGTH
  MAX_TEXT_LENGTH = 140

  # Applies rule additions and chat-driven removals emitted by a Gemini turn onto the session.
  # Deduplicates day exceptions by [date, slot] and week constraints by normalized text,
  # enforces the 2-week planning horizon on day_exception dates, and persists atomically.
  #
  # @param session [AiChatSession]
  # @param raw_rules [Array<Hash>]
  # @param horizon [PlanningHorizon]
  # @return [Array<Hash>] Updated array of persisted conversation rules.
  def apply_turn_rules!(session:, raw_rules:, horizon:)
    incoming = Array(raw_rules).select { |r| r.is_a?(Hash) }.map(&:stringify_keys)
    return session.active_conversation_rules if incoming.empty?

    ActiveRecord::Base.transaction do
      session.with_lock do
        current_rules = session.active_conversation_rules
        rules_by_id = current_rules.index_by { |r| r["id"].to_s }

        incoming.each do |entry|
          action = entry["action"].to_s.strip.downcase
          if action == "remove"
            remove_id = entry["rule_id"].to_s.strip
            rules_by_id.delete(remove_id) if remove_id.present?
            next
          end

          normalized = normalize_rule(entry, horizon: horizon)
          next unless normalized

          if normalized["kind"] == "day_exception"
            prune_conflicting_day_exceptions!(rules_by_id, normalized)
          end

          existing = rules_by_id[normalized["id"]]
          if existing && normalized["kind"] == "week_constraint"
            next
          elsif existing && existing["created_at"].present?
            normalized["created_at"] = existing["created_at"]
          end
          rules_by_id[normalized["id"]] = normalized
        end

        updated = rules_by_id.values.last(MAX_RULES_PER_SESSION)
        session.update!(conversation_rules: updated)
        updated
      end
    end
  end

  # Removes a single conversation rule by its stable ID from the session (triggered by UI × click).
  #
  # @param session [AiChatSession]
  # @param rule_id [String]
  # @return [Boolean] true if a rule was removed, false otherwise.
  def remove_rule!(session:, rule_id:)
    target_id = rule_id.to_s.strip
    return false if target_id.blank?

    ActiveRecord::Base.transaction do
      session.with_lock do
        current_rules = session.active_conversation_rules
        remaining = current_rules.reject { |r| r["id"].to_s == target_id }
        return false if remaining.size == current_rules.size

        session.update!(conversation_rules: remaining)
        true
      end
    end
  end

  # Formats a concise Spanish chip label for display in the AI chat rules strip.
  #
  # @param rule [Hash]
  # @return [String]
  def self.chip_label(rule)
    r = rule.stringify_keys
    if r["kind"] == "day_exception"
      date = PlanningWeek.parse_date(r["date"])
      day_prefix = if date
                     day_short = I18n.t("days_of_week_short.#{date.strftime('%A').downcase}")
                     "#{day_short} #{date.day}"
      else
                     r["date_label"].to_s
      end
      slot_suffix = case r["slot"]
      when "lunch" then " #{I18n.t('ai_chat_sessions.rules.slot_lunch_short')}"
      when "dinner" then " #{I18n.t('ai_chat_sessions.rules.slot_dinner_short')}"
      else ""
      end
      label = r["label"].presence || MealPlan.default_exception_label(r["exception_kind"]) || r["text"].to_s
      "#{day_prefix}#{slot_suffix} · #{label}"
    else
      r["label"].presence || r["text"].to_s.truncate(MAX_LABEL_LENGTH)
    end
  end

  private

  # Prevents contradictory day_exception rules on the same date:
  # adding an "all_day" exception supersedes per-slot ("lunch"/"dinner") rules on that date,
  # and adding a per-slot exception supersedes an existing "all_day" rule on that date
  # while allowing independent "lunch" and "dinner" exceptions to coexist.
  #
  # @param rules_by_id [Hash<String, Hash>]
  # @param normalized [Hash]
  # @return [void]
  def prune_conflicting_day_exceptions!(rules_by_id, normalized)
    date = normalized["date"].to_s
    return if date.blank?

    if normalized["slot"] == "all_day"
      rules_by_id.delete("rule-exc-#{date}-lunch")
      rules_by_id.delete("rule-exc-#{date}-dinner")
    else
      rules_by_id.delete("rule-exc-#{date}-all_day")
    end
  end

  # Normalizes a single incoming rule hash into either a day_exception or week_constraint rule.
  #
  # @param entry [Hash]
  # @param horizon [PlanningHorizon]
  # @return [Hash, nil]
  def normalize_rule(entry, horizon:)
    kind = infer_rule_kind(entry)
    return nil unless RULE_KINDS.include?(kind)

    if kind == "day_exception"
      normalize_day_exception(entry, horizon: horizon)
    else
      normalize_week_constraint(entry)
    end
  end

  # Infers the structured rule kind, skipping permanent household diet rules (out of scope for FEAT-28).
  #
  # @param entry [Hash]
  # @return [String, nil]
  def infer_rule_kind(entry)
    explicit = entry["kind"].to_s.strip.downcase
    return explicit if RULE_KINDS.include?(explicit)
    return nil if entry["scope"].to_s.strip.downcase == "permanent"
    return "day_exception" if entry["date"].present? && entry["exception_kind"].present?
    return "week_constraint" if entry["scope"].to_s.strip.downcase == "temporary" && entry["text"].present?

    nil
  end

  # Normalizes a day/slot exception rule, enforcing the 2-week horizon and MealPlan::EXCEPTION_KINDS.
  #
  # @param entry [Hash]
  # @param horizon [PlanningHorizon]
  # @return [Hash, nil]
  def normalize_day_exception(entry, horizon:)
    parsed_date = PlanningWeek.parse_date(entry["date"])
    return nil unless parsed_date && horizon.include?(parsed_date)

    raw_slot = entry["slot"].to_s.strip.downcase
    slot = EXCEPTION_SLOTS.include?(raw_slot) ? raw_slot : "all_day"

    raw_exc_kind = entry["exception_kind"].to_s.strip.downcase
    exception_kind = MealPlan::EXCEPTION_KINDS.include?(raw_exc_kind) ? raw_exc_kind : "eating_out"

    label = entry["label"].to_s.strip.truncate(MAX_LABEL_LENGTH, omission: "").presence ||
            MealPlan.default_exception_label(exception_kind)
    text = entry["text"].to_s.strip.truncate(MAX_TEXT_LENGTH, omission: "").presence || label
    iso_date = parsed_date.iso8601

    {
      "id" => "rule-exc-#{iso_date}-#{slot}",
      "kind" => "day_exception",
      "date" => iso_date,
      "date_label" => horizon.format_spanish_date(parsed_date),
      "slot" => slot,
      "exception_kind" => exception_kind,
      "label" => label,
      "text" => text,
      "created_at" => Time.current.iso8601
    }
  end

  # Normalizes a week-wide constraint rule with deterministic SHA-256 deduplication ID.
  #
  # @param entry [Hash]
  # @return [Hash, nil]
  def normalize_week_constraint(entry)
    text = entry["text"].to_s.strip.truncate(MAX_TEXT_LENGTH, omission: "")
    label = entry["label"].to_s.strip.truncate(MAX_LABEL_LENGTH, omission: "")
    return nil if text.blank? && label.blank?

    text = label if text.blank?
    label = text.truncate(MAX_LABEL_LENGTH, omission: "") if label.blank?
    digest = Digest::SHA256.hexdigest(text.downcase.gsub(/\s+/, " "))[0, 10]

    {
      "id" => "rule-wk-#{digest}",
      "kind" => "week_constraint",
      "label" => label,
      "text" => text,
      "created_at" => Time.current.iso8601
    }
  end
end
