# Handles conversational pantry & fridge inventory updates (text and multimodal voice notes)
# using Gemini Flash-Lite with human-in-the-loop confirmation and atomic DB application.
class PantryCopilotService
  class InvalidAudioError < StandardError; end
  class InvalidSessionModeError < StandardError; end

  # Maximum permitted audio upload size (2 MB).
  MAX_AUDIO_BYTES = 2.megabytes

  # Allowlisted base audio MIME types accepted for inline Gemini transcription.
  ALLOWED_AUDIO_MIME_TYPES = %w[
    audio/webm
    audio/mp4
    audio/mpeg
    audio/ogg
    audio/wav
    audio/x-m4a
    audio/aac
  ].freeze

  # Canonical MIME aliases normalized before sending inline audio to Gemini.
  AUDIO_MIME_ALIASES = {
    "audio/m4a" => "audio/mp4"
  }.freeze

  # Normalizes a raw Content-Type header to its canonical lowercase base MIME type.
  #
  # @param raw_mime [String, nil] Raw Content-Type or MIME string.
  # @return [String] Normalized base MIME type.
  def self.normalize_audio_mime_type(raw_mime)
    base = raw_mime.to_s.split(";").first.to_s.strip.downcase
    AUDIO_MIME_ALIASES.fetch(base, base)
  end

  # Initializes the service with an optional GeminiClient dependency.
  #
  # @param gemini_client [GeminiClient, nil]
  def initialize(gemini_client: nil)
    @gemini_client = gemini_client
  end

  # Conducts a text or voice pantry update turn with Gemini Flash-Lite.
  # Raw audio bytes are validated, sent inline in memory, and immediately discarded.
  # Proposed changes are persisted in session.pending_pantry_changes without mutating ingredients.
  #
  # @param session [AiChatSession] Must be a pantry-mode session.
  # @param user_message [String, nil] Optional Spanish text message.
  # @param audio_upload [ActionDispatch::Http::UploadedFile, #read, nil] Optional audio recording.
  # @return [AiChatMessage] The persisted assistant message.
  # @raise [InvalidSessionModeError] if session is not in pantry mode.
  # @raise [InvalidAudioError] if audio exceeds MAX_AUDIO_BYTES or has an unsupported MIME type.
  def converse!(session:, user_message: nil, audio_upload: nil)
    raise InvalidSessionModeError, "Session must be in pantry mode" unless session.pantry_mode?

    audio_bytes = nil
    audio_mime_type = nil

    if audio_upload.present?
      audio_bytes, audio_mime_type = extract_and_validate_audio!(audio_upload)
    end

    cleaned_message = user_message.to_s.strip
    history = session.ai_chat_messages.last(12).map { |msg| { role: msg.role, content: msg.content } }
    extraction = extract_pantry_update(
      user_message: cleaned_message,
      audio_bytes: audio_bytes,
      audio_mime_type: audio_mime_type,
      history: history
    )

    persisted_user_text = if audio_bytes.present?
                            transcript = extraction[:transcript].presence || I18n.t("ai_chat_sessions.pantry.voice_note_fallback")
                            "🎤 #{transcript}"
    else
                            cleaned_message
    end

    stage_changes!(
      session: session,
      user_text: persisted_user_text,
      reply: extraction[:reply],
      sanitized_changes: extraction[:changes]
    ).fetch(:assistant_message)
  end

  # Extracts and sanitizes structured pantry changes from Spanish text or in-memory audio
  # using Gemini Flash-Lite without mutating the database.
  #
  # @param user_message [String, nil] Optional Spanish text message.
  # @param audio_bytes [String, nil] Optional validated raw audio bytes.
  # @param audio_mime_type [String, nil] Optional validated base audio MIME type.
  # @param history [Array<Hash>] Prior conversation turns for multi-turn chat sessions.
  # @return [Hash] Structured hash containing :reply, :transcript, and sanitized :changes.
  def extract_pantry_update(user_message: nil, audio_bytes: nil, audio_mime_type: nil, history: [])
    cleaned_message = user_message.to_s.strip
    turns = Array(history).dup
    turns << { role: "user", content: cleaned_message } if cleaned_message.present? && audio_bytes.nil?

    response = client.generate_pantry_update(
      system_instruction: build_pantry_system_instruction,
      messages: turns,
      audio_bytes: audio_bytes,
      audio_mime_type: audio_mime_type
    )

    {
      reply: response[:reply].presence || I18n.t("ai_chat_sessions.pantry.default_reply"),
      transcript: response[:transcript].presence,
      changes: sanitize_changes(response[:changes])
    }
  end

  # Persists user/assistant messages and merges sanitized pending pantry changes into a pantry session.
  #
  # @param session [AiChatSession] Target pantry-mode session.
  # @param user_text [String] Persisted user message or prefixed transcript.
  # @param reply [String] Assistant reply text in Spanish.
  # @param sanitized_changes [Array<Hash>] Sanitized change hashes to merge.
  # @return [Hash] Hash containing :assistant_message and :pending_changes.
  # @raise [InvalidSessionModeError] if session is not in pantry mode.
  def stage_changes!(session:, user_text:, reply:, sanitized_changes:)
    raise InvalidSessionModeError, "Session must be in pantry mode" unless session.pantry_mode?

    assistant_message = nil
    merged_changes = nil

    session.with_lock do
      merged_changes = merge_pending_changes(session.pending_pantry_changes, sanitized_changes)
      session.ai_chat_messages.create!(role: "user", content: user_text)
      assistant_message = session.ai_chat_messages.create!(
        role: "assistant",
        content: reply.presence || I18n.t("ai_chat_sessions.pantry.default_reply")
      )
      session.update!(pending_pantry_changes: merged_changes)
    end

    { assistant_message: assistant_message, pending_changes: merged_changes }
  end

  # Atomically applies an array of sanitized pantry changes directly to the Ingredient catalog.
  #
  # @param sanitized_changes [Array<Hash>] Sanitized change hashes from #extract_pantry_update.
  # @return [Array<Hash>] Applied change records with English keys for API serialization.
  def apply_sanitized_changes!(sanitized_changes)
    changes = merge_pending_changes([], Array(sanitized_changes).select { |c| c.is_a?(Hash) })
    return [] if changes.empty?

    applied = []
    ActiveRecord::Base.transaction do
      prefetched_by_id = preload_ingredients_by_id(changes)

      changes.each do |change|
        status = change["stock_status"].to_s
        next unless Ingredient::STOCK_STATUSES.include?(status)

        ingredient = resolve_ingredient_for_change!(change, prefetched_by_id: prefetched_by_id)
        created = ingredient.previously_new_record?
        previous_status = ingredient.stock_status
        raw_qty = change["stock_quantity"].to_s.strip.presence
        quantity = (ingredient.pantry_staple? || status == "out_of_stock") ? nil : raw_qty&.slice(0, 120)
        ingredient.update_stock!(status: status, quantity: quantity)

        applied << {
          ingredient_id: ingredient.id,
          name: ingredient.name,
          supermarket_section: ingredient.supermarket_section,
          pantry_staple: ingredient.pantry_staple?,
          stock_status: ingredient.stock_status,
          stock_quantity: ingredient.stock_quantity,
          previous_status: previous_status,
          created: created
        }
      end
    end

    applied
  end

  # Atomically applies selected pending pantry changes to the Ingredient catalog
  # and clears session.pending_pantry_changes.
  #
  # @param session [AiChatSession]
  # @param selected_change_ids [Array<String>, nil] Optional list of change_ids to apply (nil applies all).
  # @return [Integer] Number of ingredients updated or created.
  def apply_pending_changes!(session:, selected_change_ids: nil)
    raise InvalidSessionModeError, "Session must be in pantry mode" unless session.pantry_mode?

    pending = Array(session.pending_pantry_changes).select { |c| c.is_a?(Hash) }
    return 0 if pending.empty?

    changes_to_apply = if selected_change_ids.nil?
                         pending
    else
                         allowed = selected_change_ids.map(&:to_s).to_set
                         pending.select { |c| allowed.include?(c["change_id"].to_s) }
    end

    return 0 if changes_to_apply.empty?

    applied_count = 0
    ActiveRecord::Base.transaction do
      prefetched_by_id = preload_ingredients_by_id(changes_to_apply)

      changes_to_apply.each do |change|
        status = change["stock_status"].to_s
        next unless Ingredient::STOCK_STATUSES.include?(status)

        ingredient = resolve_ingredient_for_change!(change, prefetched_by_id: prefetched_by_id)
        raw_qty = change["stock_quantity"].to_s.strip.presence
        quantity = (ingredient.pantry_staple? || status == "out_of_stock") ? nil : raw_qty&.slice(0, 120)
        ingredient.update_stock!(status: status, quantity: quantity)
        applied_count += 1
      end

      session.update!(pending_pantry_changes: [])
    end

    applied_count
  end

  # Clears all unconfirmed pending pantry changes from the session without mutating ingredients.
  #
  # @param session [AiChatSession]
  # @return [Boolean]
  # @raise [InvalidSessionModeError] if session is not in pantry mode.
  def discard_pending_changes!(session:)
    raise InvalidSessionModeError, "Session must be in pantry mode" unless session.pantry_mode?

    session.update!(pending_pantry_changes: [])
  end

  private

  # Lazily instantiates a Flash-Lite GeminiClient.
  #
  # @return [GeminiClient]
  def client
    @gemini_client ||= GeminiClient.new(profile: :lite)
  end

  # Validates audio size and base MIME type and reads bytes in memory.
  #
  # @param upload [#read, #content_type, #size]
  # @return [Array(String, String)] [raw_bytes, base_mime_type]
  # @raise [InvalidAudioError]
  def extract_and_validate_audio!(upload)
    raw_mime = upload.respond_to?(:content_type) ? upload.content_type.to_s : ""
    base_mime = self.class.normalize_audio_mime_type(raw_mime)

    unless ALLOWED_AUDIO_MIME_TYPES.include?(base_mime)
      raise InvalidAudioError, "Unsupported audio MIME type: #{base_mime}"
    end

    if upload.respond_to?(:size) && upload.size.to_i > MAX_AUDIO_BYTES
      raise InvalidAudioError, "Audio exceeds maximum size of #{MAX_AUDIO_BYTES} bytes"
    end

    upload.rewind if upload.respond_to?(:rewind)
    bytes = upload.read.to_s
    raise InvalidAudioError, "Audio payload is empty" if bytes.empty?
    raise InvalidAudioError, "Audio exceeds maximum size of #{MAX_AUDIO_BYTES} bytes" if bytes.bytesize > MAX_AUDIO_BYTES

    [ bytes, base_mime ]
  end

  # Builds the grounded pantry system prompt including all EXISTING_INGREDIENTS.
  #
  # @return [String]
  def build_pantry_system_instruction
    existing = Ingredient.order(:name).map do |ing|
      {
        id: ing.id,
        name: ing.name,
        supermarket_section: ing.supermarket_section,
        pantry_staple: ing.pantry_staple?,
        stock_status: ing.stock_status,
        stock_quantity: ing.stock_quantity
      }
    end

    <<~PROMPT
      You are the DailyMeals Kitchen Pantry & Fridge Assistant for a Venezuelan household.
      Always write your `reply` in friendly, concise Spanish.

      RULES:
      - Parse what the user bought, has on hand, is running low on, or ran out of.
      - Match each mentioned item against EXISTING_INGREDIENTS below (handle plurals, missing accents, and Venezuelan cuts like "pollo" -> "Pechuga de pollo" when obvious, "plátanos" -> "Plátano maduro", "caraotas", etc.).
      - When an item matches an existing ingredient, set `ingredient_id` to its exact integer `id`, reuse its exact `name`, `supermarket_section`, and `pantry_staple`.
      - Only set `ingredient_id` to null when the item truly does not exist in EXISTING_INGREDIENTS.
      - Allowed `supermarket_section` values: #{Ingredient::SECTIONS.join(', ')}.
      - Allowed `stock_status` values: "in_stock" (comprado / hay), "low" (queda poco), "out_of_stock" (se acabó / agotado).
      - Set `pantry_staple` to `true` for dry/long-life staples (arroz, aceite, pasta, sal, harina, granos, condimentos, café, azúcar) and `false` for fresh/perishable items (carnes, verduras, frutas, lácteos, pan).
      - For perishables (`pantry_staple: false`) with `stock_status` "in_stock" or "low", capture human-readable Spanish `stock_quantity` if mentioned (e.g., "1 kg", "4 unidades", "medio paquete"). For `pantry_staple: true` or `out_of_stock`, set `stock_quantity` to null.
      - When audio is provided, transcribe the spoken Spanish accurately into `transcript`. For text turns, set `transcript` to null.

      EXISTING_INGREDIENTS (JSON):
      #{existing.to_json}
    PROMPT
  end

  # Validates and normalizes proposed changes from Gemini against the database.
  #
  # @param raw_changes [Array<Hash>]
  # @return [Array<Hash>]
  def sanitize_changes(raw_changes)
    return [] unless raw_changes.is_a?(Array)

    all_ingredients = Ingredient.all.to_a
    by_id = all_ingredients.index_by(&:id)
    by_downcase_name = all_ingredients.index_by { |ing| ing.name.downcase.strip }

    raw_changes.filter_map do |entry|
      next unless entry.is_a?(Hash)

      raw_name = (entry["name"] || entry[:name]).to_s.strip
      next if raw_name.blank?

      raw_status = (entry["stock_status"] || entry[:stock_status]).to_s.strip
      next unless Ingredient::STOCK_STATUSES.include?(raw_status)

      raw_id = entry["ingredient_id"] || entry[:ingredient_id]
      matched = (raw_id.present? ? by_id[raw_id.to_i] : nil) || by_downcase_name[raw_name.downcase]

      pantry_staple = matched ? matched.pantry_staple? : ActiveModel::Type::Boolean.new.cast(entry["pantry_staple"] || entry[:pantry_staple]) || false
      section = matched ? matched.supermarket_section : Ingredient.normalize_section(entry["supermarket_section"] || entry[:supermarket_section])
      raw_qty = (entry["stock_quantity"] || entry[:stock_quantity]).to_s.strip.presence
      resolved_qty = (pantry_staple || raw_status == "out_of_stock") ? nil : raw_qty&.slice(0, 120)

      {
        "ingredient_id" => matched&.id,
        "name" => matched ? matched.name : raw_name,
        "supermarket_section" => section,
        "pantry_staple" => pantry_staple,
        "stock_status" => raw_status,
        "stock_quantity" => resolved_qty,
        "previous_status" => matched ? matched.stock_status : "out_of_stock",
        "is_new" => matched.nil?
      }
    end
  end

  # Merges new sanitized changes into existing pending_pantry_changes, deduplicating by
  # ingredient_id or downcased name and assigning stable change_id tokens.
  #
  # @param existing [Array<Hash>]
  # @param incoming [Array<Hash>]
  # @return [Array<Hash>]
  def merge_pending_changes(existing, incoming)
    merged = []
    index_by_key = {}

    (Array(existing) + Array(incoming)).each do |item|
      next unless item.is_a?(Hash)

      key = item["ingredient_id"].present? ? "id:#{item['ingredient_id']}" : "name:#{item['name'].to_s.downcase.strip}"
      if index_by_key.key?(key)
        merged[index_by_key[key]] = item.dup
      else
        index_by_key[key] = merged.length
        merged << item.dup
      end
    end

    merged.each_with_index.map do |item, idx|
      item.merge("change_id" => "chg-#{idx}")
    end
  end

  # Preloads existing Ingredients referenced by a batch of change hashes in one query.
  #
  # @param changes [Array<Hash>]
  # @return [Hash{Integer => Ingredient}]
  def preload_ingredients_by_id(changes)
    ids = changes.filter_map { |change| change["ingredient_id"].presence&.to_i }.uniq
    return {} if ids.empty?

    Ingredient.where(id: ids).index_by(&:id)
  end

  # Finds or creates the Ingredient referenced by a sanitized pending change.
  #
  # @param change [Hash]
  # @param prefetched_by_id [Hash{Integer => Ingredient}]
  # @return [Ingredient]
  def resolve_ingredient_for_change!(change, prefetched_by_id: {})
    if change["ingredient_id"].present?
      ingredient_id = change["ingredient_id"].to_i
      found = prefetched_by_id[ingredient_id] || Ingredient.find_by(id: ingredient_id)
      return found if found
    end

    ActiveRecord::Base.transaction(requires_new: true) do
      Ingredient.find_or_create_normalized!(
        name: change["name"],
        supermarket_section: change["supermarket_section"],
        pantry_staple: ActiveModel::Type::Boolean.new.cast(change["pantry_staple"]) || false
      )
    end
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    existing = Ingredient.where("LOWER(name) = ?", change["name"].to_s.strip.downcase).first
    return existing if existing

    raise
  end
end
