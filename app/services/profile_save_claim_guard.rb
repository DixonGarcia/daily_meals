# Defense-in-depth server-side guard that strips false diet-profile persistence claims
# (e.g. "He guardado la alergia al camarón en tu perfil") from Gemini chat replies before
# persisting the assistant message, replacing them with a localized confirmation notice.
class ProfileSaveClaimGuard
  # Negated save verbs (e.g. "no la he guardado", "aún no se guardó") are truthful and preserved.
  NEGATED_SAVE_REGEX = /\b(?:no|aun\s+no|todavia\s+no|sin)\s+(?:(?:la|lo|las|los|te|se)\s+)*(?:(?:he|hemos|ha|han)\s+)?(?:guardad[oa]s?|guarde|guardamos|guardo|agregad[oa]s?|agregue|agregamos|agrego|anadid[oa]s?|anadi|anadimos|anado|registrad[oa]s?|registre|registramos|registro|actualizad[oa]s?|actualice|actualizamos|actualizo|almacenad[oa]s?|almacene|almacenamos|almaceno|incorporad[oa]s?|incorpore|incorporamos|incorporo)\b/i

  # Strong persistence verbs claiming the assistant already saved or updated something.
  STRONG_SAVE_VERB_REGEX = /\b(?:(?:he|hemos)\s+(?:guardado|agregado|anadido|registrado|incluido|actualizado|almacenado|incorporado)|guarde|guardamos|guardo|agregue|agregamos|agrego|anadi|anadimos|anado|registre|registramos|registro|inclui|incluimos|actualice|actualizamos|actualizo|almacene|almacenamos|incorpore|incorporamos|(?:quedo|queda|quedaron|fue|fueron)\s+(?:guardad[oa]s?|agregad[oa]s?|anadid[oa]s?|registrad[oa]s?|incluid[oa]s?|actualizad[oa]s?|almacenad[oa]s?|incorporad[oa]s?)|se\s+(?:(?:ha|han)\s+)?(?:guardo|guardado|agrego|agregado|anadio|anadido|registro|registrado|actualizo|actualizado|almaceno|almacenado|incorporo|incorporado))\b/i

  # Weaker note-taking verbs only count as false profile claims when paired with an explicit profile target.
  NOTE_SAVE_VERB_REGEX = /\b(?:(?:he|hemos)\s+anotado|anote|anotamos|(?:quedo|queda|fue)\s+anotad[oa]s?)\b/i

  # Explicit references to the household diet profile or permanent persistence.
  PROFILE_TARGET_REGEX = /\b(?:(?:en|a)\s+(?:tu|el|su)\s+perfil|perfil\s+de\s+dieta|perfil\s+dietetico|perfil\s+del\s+hogar|tu\s+perfil(?:\s+de\s+dieta)?|tus\s+reglas\s+de\s+dieta|de\s+forma\s+permanente|permanentemente)\b/i

  # Diet preference kinds (allergy, dislike, preparation) that require confirmation before saving.
  PREFERENCE_TARGET_REGEX = /\b(?:alergias?|alergenos?|preferencias?\s+(?:de\s+dieta|alimentarias?|de\s+preparacion|permanentes?)|restricciones?\s+(?:alimentarias?|de\s+dieta|permanentes?)|no\s+(?:nos|les|me|te)\s+gusta|disgustos?\s+por)\b/i

  CLAUSE_SPLIT_REGEX = /(?:,\s*|\s+)(?:y|e|adem[aá]s|tambi[eé]n)\s+/i
  SENTENCE_BOUNDARY_REGEX = /(?<=[.!?;])\s+/

  # Sanitizes an assistant reply by removing sentences or trailing clauses that falsely claim
  # a diet profile preference was already saved, and appends a localized confirmation notice.
  #
  # @param reply [String, nil] Raw assistant reply text from Gemini.
  # @param profile_suggestions [Array<Hash>] Sanitized pending profile suggestions for this turn.
  # @return [String] Sanitized reply safe to persist and display.
  def sanitize(reply, profile_suggestions: [])
    text = reply.to_s.strip
    return "" if text.blank?

    stripped = false
    cleaned_lines = text.split("\n").filter_map do |line|
      cleaned_line, line_stripped = sanitize_line(line)
      stripped ||= line_stripped
      cleaned_line.presence
    end

    return text unless stripped

    notice = if Array(profile_suggestions).any?
               I18n.t("ai_chat_sessions.profile_suggestions.pending_confirmation_notice")
    else
               I18n.t("ai_chat_sessions.profile_suggestions.not_saved_notice")
    end

    body = cleaned_lines.join("\n").strip
    return notice if body.blank?
    return body if body.include?(notice)

    "#{body}\n#{notice}"
  end

  private

  # Sanitizes a single line by splitting on sentence/semicolon boundaries and removing
  # any segment containing a false profile save claim.
  #
  # @param line [String]
  # @return [Array(String, Boolean)] Tuple of [cleaned_line, any_stripped].
  def sanitize_line(line)
    stripped = false
    segments = line.strip.split(SENTENCE_BOUNDARY_REGEX)

    kept_segments = segments.filter_map do |segment|
      if false_save_claim?(segment)
        stripped = true
        salvaged = salvage_safe_prefix(segment)
        salvaged.presence
      else
        segment.strip.presence
      end
    end

    cleaned = kept_segments.join(" ").strip
    cleaned = cleaned.sub(/\A[-*•]\s*\z/, "")
    cleaned = "#{cleaned.sub(/[;,: ]+\z/, '')}." if stripped && cleaned.match?(/[;,:]\z/)
    [ cleaned, stripped ]
  end

  # Attempts to preserve the safe left-hand clause when a single sentence joins a valid
  # statement and a false save claim via a coordinating conjunction (e.g. "Propongo X y he guardado...").
  #
  # @param segment [String]
  # @return [String, nil]
  def salvage_safe_prefix(segment)
    parts = segment.split(CLAUSE_SPLIT_REGEX)
    return nil if parts.length < 2

    safe_parts = []
    parts.each do |part|
      break if false_save_claim?(part)

      safe_parts << part.strip
    end

    return nil if safe_parts.empty? || safe_parts.length == parts.length

    prefix = safe_parts.join(" y ").sub(/[,;:\s]+\z/, "").strip
    return nil if prefix.blank?

    prefix.match?(/[.!?]\z/) ? prefix : "#{prefix}."
  end

  # Returns true when a Spanish text segment falsely claims the assistant saved, added,
  # recorded, or updated a preference in the household diet profile.
  #
  # @param segment [String]
  # @return [Boolean]
  def false_save_claim?(segment)
    raw = segment.to_s.strip
    return false if raw.blank? || raw.end_with?("?")

    normalized = I18n.transliterate(raw).downcase.gsub(/\s+/, " ").strip
    return false if normalized.match?(NEGATED_SAVE_REGEX)

    has_profile_target = normalized.match?(PROFILE_TARGET_REGEX)
    has_preference_target = normalized.match?(PREFERENCE_TARGET_REGEX)

    if normalized.match?(STRONG_SAVE_VERB_REGEX)
      return has_profile_target || has_preference_target
    end

    normalized.match?(NOTE_SAVE_VERB_REGEX) && has_profile_target
  end
end
