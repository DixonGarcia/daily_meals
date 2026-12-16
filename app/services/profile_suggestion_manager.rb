require "digest"

# Sanitizes, deduplicates, accepts, and dismisses lasting diet profile suggestions
# (allergy, dislike, preparation) detected during menu-mode AI chat turns.
class ProfileSuggestionManager
  KINDS = HouseholdSetting::PROFILE_SUGGESTION_KINDS
  MAX_SUGGESTIONS_PER_TURN = 3
  MAX_TEXT_LENGTH = 140

  REDUNDANT_PREFIX_REGEX = /\A(?:alergias?|no\s+nos\s+gusta|no\s+me\s+gusta|preparaci[oó]n)\s*:\s*/i

  # One-off / temporary Spanish phrases that must never be offered for permanent profile saving.
  TEMPORARY_PATTERNS = [
    /\bhoy\b/i,
    /\bma[nñ]ana\b/i,
    /\besta\s+noche\b/i,
    /\besta\s+semana\b/i,
    /\bpr[oó]xima\s+semana\b/i,
    /\beste\s+fin\s+de\s+semana\b/i,
    /\bestos\s+d[ií]as\b/i,
    /\bno\s+tengo\b/i,
    /\bno\s+tenemos\b/i,
    /\bse\s+(?:nos\s+)?acab(?:[oó]|aron)\b/i,
    /\b(?:me\s+qued[eé]|nos\s+quedamos)\s+sin\b/i,
    /\bsolo\s+(?:por\s+)?(?:hoy|esta\s+vez|esta\s+semana)\b/i,
    /\besta\s+vez\b/i,
    /\bpor\s+(?:hoy|ahora)\b/i,
    /\btemporal(?:mente)?\b/i
  ].freeze

  # Sanitizes and filters raw Gemini profile_suggestions for a single turn:
  # - validates kind in KINDS and non-blank text,
  # - strips redundant prefixes if emitted by the LLM,
  # - drops temporary/one-off statements,
  # - drops entries already saved in HouseholdSetting#diet_guidelines,
  # - drops entries already offered/accepted/dismissed in the SAME AiChatSession,
  # - caps at MAX_SUGGESTIONS_PER_TURN.
  #
  # @param raw_suggestions [Array<Hash>]
  # @param session [AiChatSession]
  # @param household_setting [HouseholdSetting, nil]
  # @return [Array<Hash>]
  def sanitize_turn_suggestions(raw_suggestions, session:, household_setting: nil)
    return [] unless raw_suggestions.is_a?(Array) && raw_suggestions.any?

    setting = household_setting || HouseholdSetting.current_or_default
    seen_in_session = collect_session_suggestion_keys(session)
    seen_in_turn = Set.new

    raw_suggestions.filter_map do |entry|
      next unless entry.is_a?(Hash)

      item = entry.stringify_keys
      kind = item["kind"].to_s.strip.downcase
      next unless KINDS.include?(kind)

      text = item["text"].to_s.gsub(/\s+/, " ").strip.sub(REDUNDANT_PREFIX_REGEX, "").strip
      text = text.sub(AllergenGuard::LEADING_ARTICLE_REGEX, "").strip if kind == "allergy"
      text = text.truncate(MAX_TEXT_LENGTH, omission: "").strip
      next if text.blank?
      next if temporary_phrase?(text)
      next if setting.includes_guideline?(kind: kind, text: text)

      dedup_key = suggestion_dedup_key(kind: kind, text: text)
      next if seen_in_session.include?(dedup_key) || seen_in_turn.include?(dedup_key)

      seen_in_turn << dedup_key

      {
        "id" => suggestion_id_for(dedup_key),
        "kind" => kind,
        "text" => text,
        "formatted_line" => HouseholdSetting.format_diet_guideline(kind: kind, text: text),
        "status" => "pending"
      }
    end.first(MAX_SUGGESTIONS_PER_TURN)
  end

  # Accepts a pending profile suggestion on an assistant message, appends it to
  # HouseholdSetting#diet_guidelines, and—for allergies—purges conflicting dishes
  # from the session's active AiChatProposal.
  #
  # @param session [AiChatSession]
  # @param message_id [Integer, String]
  # @param suggestion_id [String]
  # @return [Hash] Result hash with :status (:accepted, :already_resolved, :not_found), :suggestion, :purged_count, :message.
  def accept!(session:, message_id:, suggestion_id:)
    target_id = suggestion_id.to_s.strip
    return { status: :not_found, suggestion: nil, purged_count: 0, message: nil } if target_id.blank?

    ActiveRecord::Base.transaction do
      session.with_lock do
        message = session.ai_chat_messages.where(role: "assistant").find_by(id: message_id)
        return { status: :not_found, suggestion: nil, purged_count: 0, message: nil } unless message

        suggestions = message.profile_suggestions_list
        matched = suggestions.find { |s| s["id"].to_s == target_id }
        return { status: :not_found, suggestion: nil, purged_count: 0, message: message } unless matched
        return { status: :already_resolved, suggestion: matched, purged_count: 0, message: message } unless matched["status"] == "pending"

        setting = HouseholdSetting.current
        setting.lock!
        setting.append_diet_guideline!(kind: matched["kind"], text: matched["text"])

        matched["status"] = "accepted"
        matched["resolved_at"] = Time.current.iso8601
        message.update!(profile_suggestions: suggestions)

        purged_count = 0
        if matched["kind"] == "allergy"
          guard = AllergenGuard.new(diet_guidelines: setting.diet_guidelines)
          purged_count = AiProposalService.new.purge_allergens_from_active_proposal!(
            session: session,
            allergen_guard: guard
          )
        end

        { status: :accepted, suggestion: matched, purged_count: purged_count, message: message }
      end
    end
  end

  # Dismisses a pending profile suggestion ("Solo esta vez") on an assistant message
  # without modifying HouseholdSetting.
  #
  # @param session [AiChatSession]
  # @param message_id [Integer, String]
  # @param suggestion_id [String]
  # @return [Hash] Result hash with :status (:dismissed, :already_resolved, :not_found), :suggestion, :message.
  def dismiss!(session:, message_id:, suggestion_id:)
    target_id = suggestion_id.to_s.strip
    return { status: :not_found, suggestion: nil, message: nil } if target_id.blank?

    ActiveRecord::Base.transaction do
      session.with_lock do
        message = session.ai_chat_messages.where(role: "assistant").find_by(id: message_id)
        return { status: :not_found, suggestion: nil, message: nil } unless message

        suggestions = message.profile_suggestions_list
        matched = suggestions.find { |s| s["id"].to_s == target_id }
        return { status: :not_found, suggestion: nil, message: message } unless matched
        return { status: :already_resolved, suggestion: matched, message: message } unless matched["status"] == "pending"

        matched["status"] = "dismissed"
        matched["resolved_at"] = Time.current.iso8601
        message.update!(profile_suggestions: suggestions)

        { status: :dismissed, suggestion: matched, message: message }
      end
    end
  end

  private

  # Returns true when the text represents a one-off or temporary situation.
  #
  # @param text [String]
  # @return [Boolean]
  def temporary_phrase?(text)
    TEMPORARY_PATTERNS.any? { |pattern| text.match?(pattern) }
  end

  # Collects normalized deduplication keys for all suggestions already offered in this session.
  #
  # @param session [AiChatSession]
  # @return [Set<String>]
  def collect_session_suggestion_keys(session)
    keys = Set.new
    return keys unless session

    session.ai_chat_messages.where(role: "assistant").pluck(:profile_suggestions).each do |list|
      Array(list).each do |entry|
        next unless entry.is_a?(Hash)

        kind = (entry["kind"] || entry[:kind]).to_s.strip.downcase
        text = (entry["text"] || entry[:text]).to_s.strip
        next if kind.blank? || text.blank?

        keys << suggestion_dedup_key(kind: kind, text: text)
      end
    end
    keys
  end

  # Builds an accent-insensitive, case-insensitive deduplication key for a kind+text pair.
  #
  # @param kind [String]
  # @param text [String]
  # @return [String]
  def suggestion_dedup_key(kind:, text:)
    normalized_text = I18n.transliterate(text.to_s).downcase.gsub(/\s+/, " ").strip
    "#{kind}|#{normalized_text}"
  end

  # Builds a deterministic short ID for a deduplication key.
  #
  # @param dedup_key [String]
  # @return [String]
  def suggestion_id_for(dedup_key)
    "psug-#{Digest::SHA256.hexdigest(dedup_key)[0, 10]}"
  end
end
