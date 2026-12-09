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
  # When HouseholdSetting#pantry_auto_apply_enabled is active, high-confidence updates for
  # existing catalog ingredients are auto-applied transactionally with a previous-state snapshot
  # stored on the assistant message for 1-tap undo; new ingredients, ad-hoc items, and
  # low-confidence matches remain staged in session.pending_pantry_changes for confirmation.
  #
  # @param session [AiChatSession] Must be a pantry-mode session.
  # @param user_message [String, nil] Optional Spanish text message.
  # @param audio_upload [ActionDispatch::Http::UploadedFile, #read, nil] Optional audio recording.
  # @param auto_apply [Boolean, nil] Optional override for HouseholdSetting#pantry_auto_apply_enabled.
  # @return [AiChatMessage] The persisted assistant message.
  # @raise [InvalidSessionModeError] if session is not in pantry mode.
  # @raise [InvalidAudioError] if audio exceeds MAX_AUDIO_BYTES or has an unsupported MIME type.
  def converse!(session:, user_message: nil, audio_upload: nil, auto_apply: nil)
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

    auto_apply_enabled = if auto_apply.nil?
                           HouseholdSetting.current_or_default.pantry_auto_apply_enabled?
    else
                           ActiveModel::Type::Boolean.new.cast(auto_apply)
    end

    persist_turn_changes!(
      session: session,
      user_text: persisted_user_text,
      reply: extraction[:reply],
      sanitized_changes: extraction[:changes],
      auto_apply_enabled: auto_apply_enabled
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

  # Atomically applies an array of sanitized pantry changes directly to Ingredient or PantryItem records.
  #
  # @param sanitized_changes [Array<Hash>] Sanitized change hashes from #extract_pantry_update.
  # @return [Array<Hash>] Applied change records with English keys for API serialization.
  def apply_sanitized_changes!(sanitized_changes)
    changes = merge_pending_changes([], Array(sanitized_changes).select { |c| c.is_a?(Hash) })
    return [] if changes.empty?

    applied = []
    ActiveRecord::Base.transaction do
      prefetched_by_id = preload_ingredients_by_id(changes)
      prefetched_ad_hoc_by_id = preload_pantry_items_by_id(changes)

      changes.each do |change|
        status = change["stock_status"].to_s
        next unless Ingredient::STOCK_STATUSES.include?(status)
        next if change["name"].to_s.strip.blank? && change["ingredient_id"].blank? && change["pantry_item_id"].blank?

        if ad_hoc_change?(change)
          applied << apply_ad_hoc_change!(change, status: status, prefetched_by_id: prefetched_ad_hoc_by_id)
        else
          applied << apply_ingredient_change!(change, status: status, prefetched_by_id: prefetched_by_id)
        end
      end
    end

    applied
  end

  # Atomically applies selected pending pantry changes to Ingredient and PantryItem records
  # and clears session.pending_pantry_changes.
  #
  # @param session [AiChatSession]
  # @param selected_change_ids [Array<String>, nil] Optional list of change_ids to apply (nil applies all).
  # @return [Integer] Number of pantry items or ingredients updated or created.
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
      prefetched_ad_hoc_by_id = preload_pantry_items_by_id(changes_to_apply)

      changes_to_apply.each do |change|
        status = change["stock_status"].to_s
        next unless Ingredient::STOCK_STATUSES.include?(status)
        next if change["name"].to_s.strip.blank? && change["ingredient_id"].blank? && change["pantry_item_id"].blank?

        if ad_hoc_change?(change)
          apply_ad_hoc_change!(change, status: status, prefetched_by_id: prefetched_ad_hoc_by_id)
        else
          apply_ingredient_change!(change, status: status, prefetched_by_id: prefetched_by_id)
        end
        applied_count += 1
      end

      session.update!(pending_pantry_changes: [])
    end

    applied_count
  end

  # Clears all unconfirmed pending pantry changes from the session without mutating pantry records.
  #
  # @param session [AiChatSession]
  # @return [Boolean]
  # @raise [InvalidSessionModeError] if session is not in pantry mode.
  def discard_pending_changes!(session:)
    raise InvalidSessionModeError, "Session must be in pantry mode" unless session.pantry_mode?

    session.update!(pending_pantry_changes: [])
  end

  # Atomically reverts an auto-applied pantry batch stored on an assistant message using its
  # exact previous-state snapshot. Ingredients modified manually after auto-apply are skipped
  # rather than overwritten.
  #
  # @param session [AiChatSession] Must be a pantry-mode session.
  # @param message_id [Integer, String] ID of the assistant message carrying pantry_applied_batch.
  # @return [Hash] Result hash with :status (:undone, :partial, :conflict, :already_undone, :not_found),
  #   :restored_count [Integer], and :skipped_names [Array<String>].
  # @raise [InvalidSessionModeError] if session is not in pantry mode.
  def undo_applied_batch!(session:, message_id:)
    raise InvalidSessionModeError, "Session must be in pantry mode" unless session.pantry_mode?

    ActiveRecord::Base.transaction do
      message = session.ai_chat_messages.where(role: "assistant").lock.find_by(id: message_id)
      return { status: :not_found, restored_count: 0, skipped_names: [] } unless message&.pantry_applied_batch?
      return { status: :already_undone, restored_count: 0, skipped_names: [] } if message.pantry_batch_undone?

      batch = message.pantry_applied_batch.deep_dup
      items = Array(batch["items"]).select { |item| item.is_a?(Hash) }
      target_ids = items.filter_map { |item| item["ingredient_id"].presence&.to_i }.uniq.sort
      locked_ingredients = Ingredient.where(id: target_ids).order(:id).lock.index_by(&:id)

      restored_count = 0
      skipped_names = []

      updated_items = items.map do |item|
        ingredient = locked_ingredients[item["ingredient_id"].to_i]
        after_snapshot = item["after"].is_a?(Hash) ? item["after"] : {}
        before_snapshot = item["before"].is_a?(Hash) ? item["before"] : {}

        if ingredient.nil? || !ingredient_matches_snapshot?(ingredient, after_snapshot)
          skipped_names << (ingredient&.name || item["name"].to_s)
          item.merge("undo_result" => "skipped")
        else
          ingredient.restore_stock!(
            status: before_snapshot["stock_status"],
            quantity: before_snapshot["stock_quantity"],
            updated_at: before_snapshot["stock_updated_at"]
          )
          restored_count += 1
          item.merge("undo_result" => "restored")
        end
      end

      batch["items"] = updated_items
      batch["undone_at"] = Time.current.iso8601(6)
      batch["restored_count"] = restored_count
      batch["skipped_names"] = skipped_names
      message.update!(pantry_applied_batch: batch)

      status = if restored_count.positive? && skipped_names.empty?
                 :undone
      elsif restored_count.positive?
                 :partial
      else
                 :conflict
      end

      { status: status, restored_count: restored_count, skipped_names: skipped_names }
    end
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

  # Builds the grounded pantry system prompt including EXISTING_INGREDIENTS and EXISTING_AD_HOC_ITEMS.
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

    existing_ad_hoc = PantryItem.order(:name).map do |item|
      {
        id: item.id,
        name: item.name,
        stock_status: item.stock_status,
        stock_quantity: item.stock_quantity,
        notes: item.notes
      }
    end

    <<~PROMPT
      You are the DailyMeals Kitchen Pantry & Fridge Assistant for a Venezuelan household.
      Always write your `reply` in friendly, concise Spanish.

      RULES:
      - Parse what the user bought, has on hand, is running low on, or ran out of.
      - Classify EVERY change using `item_type`:
        * `"ingredient"`: reusable raw/cooking ingredients bought at the market (e.g., "Pechuga de pollo", "Plátano maduro", "Arroz", "Tomate", "Aceite").
        * `"ad_hoc"`: cooked leftovers, prepared meals, homemade sauces, or one-off fridge items that do NOT belong in a reusable recipe ingredient catalog (e.g., "Sobras de pasta", "Salsa preparada", "Arroz cocido de ayer", "Pollo horneado que sobró", "Torta").
      - For `"ingredient"` items: match against EXISTING_INGREDIENTS below (handle plurals, missing accents, and Venezuelan cuts like "pollo" -> "Pechuga de pollo" when obvious, "plátanos" -> "Plátano maduro", "caraotas", etc.). When matched, set `ingredient_id` to its exact integer `id`, `pantry_item_id` to null, and reuse its exact `name`, `supermarket_section`, and `pantry_staple`. Only set `ingredient_id` to null when the ingredient truly does not exist in EXISTING_INGREDIENTS.
      - For `"ad_hoc"` items: match against EXISTING_AD_HOC_ITEMS below. When matched, set `pantry_item_id` to its exact integer `id`, `ingredient_id` to null, and reuse its exact `name`. Set `supermarket_section` to "Otros" and `pantry_staple` to false.
      - Set `confidence` to `"high"` ONLY when matching an existing catalog ingredient from EXISTING_INGREDIENTS with an exact `ingredient_id` and unambiguous user intent. Set `confidence` to `"low"` whenever the match is ambiguous, uncertain, creates a new ingredient (`ingredient_id: null`), or is `"ad_hoc"`.
      - Allowed `supermarket_section` values: #{Ingredient::SECTIONS.join(', ')}.
      - Allowed `stock_status` values: "in_stock" (comprado / hay), "low" (queda poco), "out_of_stock" (se acabó / agotado).
      - Set `pantry_staple` to `true` for dry/long-life staples (arroz, aceite, pasta, sal, harina, granos, condimentos, café, azúcar) and `false` for fresh/perishable items (carnes, verduras, frutas, lácteos, pan) and all `"ad_hoc"` items.
      - For perishables (`pantry_staple: false`) and `"ad_hoc"` items with `stock_status` "in_stock" or "low", capture human-readable Spanish `stock_quantity` if mentioned (e.g., "1 kg", "4 unidades", "2 porciones", "1 envase"). For `pantry_staple: true` or `out_of_stock`, set `stock_quantity` to null.
      - When audio is provided, transcribe the spoken Spanish accurately into `transcript`. For text turns, set `transcript` to null.

      EXISTING_INGREDIENTS (JSON):
      #{existing.to_json}

      EXISTING_AD_HOC_ITEMS (JSON):
      #{existing_ad_hoc.to_json}
    PROMPT
  end

  # Validates and normalizes proposed changes from Gemini against both Ingredient and PantryItem records.
  #
  # @param raw_changes [Array<Hash>]
  # @return [Array<Hash>]
  def sanitize_changes(raw_changes)
    return [] unless raw_changes.is_a?(Array) && raw_changes.any?

    all_ingredients = Ingredient.all.to_a
    ing_by_id = all_ingredients.index_by(&:id)
    ing_by_downcase_name = all_ingredients.index_by { |ing| ing.name.downcase.strip }

    all_ad_hoc = PantryItem.all.to_a
    ad_hoc_by_id = all_ad_hoc.index_by(&:id)
    ad_hoc_by_downcase_name = all_ad_hoc.index_by { |item| item.name.downcase.strip }

    raw_changes.filter_map do |entry|
      next unless entry.is_a?(Hash)

      raw_name = (entry["name"] || entry[:name]).to_s.strip
      next if raw_name.blank?

      raw_status = (entry["stock_status"] || entry[:stock_status]).to_s.strip
      next unless Ingredient::STOCK_STATUSES.include?(raw_status)

      raw_type = (entry["item_type"] || entry[:item_type]).to_s.strip.downcase
      raw_ing_id = entry["ingredient_id"] || entry[:ingredient_id]
      raw_ad_hoc_id = entry["pantry_item_id"] || entry[:pantry_item_id]
      raw_confidence = (entry["confidence"] || entry[:confidence]).to_s.strip.downcase

      matched_ing_by_id = raw_ing_id.present? ? ing_by_id[raw_ing_id.to_i] : nil
      matched_ing = matched_ing_by_id || ing_by_downcase_name[raw_name.downcase]
      matched_ad_hoc_by_id = raw_ad_hoc_id.present? ? ad_hoc_by_id[raw_ad_hoc_id.to_i] : nil
      matched_ad_hoc = matched_ad_hoc_by_id || ad_hoc_by_downcase_name[raw_name.downcase]

      is_ad_hoc = if raw_type == "ad_hoc"
                    true
      elsif matched_ing.nil? && matched_ad_hoc_by_id.present?
                    true
      elsif raw_type == "ingredient"
                    false
      else
                    matched_ing.nil? && matched_ad_hoc.present?
      end

      raw_qty = (entry["stock_quantity"] || entry[:stock_quantity]).to_s.strip.presence

      if is_ad_hoc
        resolved_qty = raw_status == "out_of_stock" ? nil : raw_qty&.slice(0, 120)
        {
          "item_type" => "ad_hoc",
          "ingredient_id" => nil,
          "pantry_item_id" => matched_ad_hoc&.id,
          "name" => matched_ad_hoc ? matched_ad_hoc.name : raw_name.slice(0, 120),
          "supermarket_section" => nil,
          "pantry_staple" => false,
          "stock_status" => raw_status,
          "stock_quantity" => resolved_qty,
          "previous_status" => matched_ad_hoc ? matched_ad_hoc.stock_status : "out_of_stock",
          "confidence" => "low",
          "is_new" => matched_ad_hoc.nil?
        }
      else
        pantry_staple = matched_ing ? matched_ing.pantry_staple? : ActiveModel::Type::Boolean.new.cast(entry["pantry_staple"] || entry[:pantry_staple]) || false
        section = matched_ing ? matched_ing.supermarket_section : Ingredient.normalize_section(entry["supermarket_section"] || entry[:supermarket_section])
        resolved_qty = (pantry_staple || raw_status == "out_of_stock") ? nil : raw_qty&.slice(0, 120)
        normalized_confidence = (matched_ing_by_id.present? && raw_confidence == "high") ? "high" : "low"

        {
          "item_type" => "ingredient",
          "ingredient_id" => matched_ing&.id,
          "pantry_item_id" => nil,
          "name" => matched_ing ? matched_ing.name : raw_name,
          "supermarket_section" => section,
          "pantry_staple" => pantry_staple,
          "stock_status" => raw_status,
          "stock_quantity" => resolved_qty,
          "previous_status" => matched_ing ? matched_ing.stock_status : "out_of_stock",
          "confidence" => normalized_confidence,
          "is_new" => matched_ing.nil?
        }
      end
    end
  end

  # Merges new sanitized changes into existing pending_pantry_changes, deduplicating by
  # item_type + record id or downcased name and assigning stable change_id tokens.
  #
  # @param existing [Array<Hash>]
  # @param incoming [Array<Hash>]
  # @return [Array<Hash>]
  def merge_pending_changes(existing, incoming)
    merged = []
    index_by_key = {}

    (Array(existing) + Array(incoming)).each do |item|
      next unless item.is_a?(Hash)

      key = pending_change_dedupe_key(item)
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

  # Computes a stable deduplication key for a pending change across ingredient and ad_hoc types.
  #
  # @param item [Hash]
  # @return [String]
  def pending_change_dedupe_key(item)
    if ad_hoc_change?(item)
      item["pantry_item_id"].present? ? "ad_hoc:id:#{item['pantry_item_id']}" : "ad_hoc:name:#{item['name'].to_s.downcase.strip}"
    else
      item["ingredient_id"].present? ? "id:#{item['ingredient_id']}" : "name:#{item['name'].to_s.downcase.strip}"
    end
  end

  # Checks whether a sanitized change hash targets an ad-hoc PantryItem.
  #
  # @param change [Hash]
  # @return [Boolean]
  def ad_hoc_change?(change)
    change["item_type"].to_s == "ad_hoc"
  end

  # Preloads existing Ingredients referenced by a batch of change hashes in one query.
  #
  # @param changes [Array<Hash>]
  # @return [Hash{Integer => Ingredient}]
  def preload_ingredients_by_id(changes)
    ids = changes.reject { |c| ad_hoc_change?(c) }.filter_map { |change| change["ingredient_id"].presence&.to_i }.uniq
    return {} if ids.empty?

    Ingredient.where(id: ids).index_by(&:id)
  end

  # Preloads existing PantryItems referenced by a batch of ad-hoc change hashes in one query.
  #
  # @param changes [Array<Hash>]
  # @return [Hash{Integer => PantryItem}]
  def preload_pantry_items_by_id(changes)
    ids = changes.select { |c| ad_hoc_change?(c) }.filter_map { |change| change["pantry_item_id"].presence&.to_i }.uniq
    return {} if ids.empty?

    PantryItem.where(id: ids).index_by(&:id)
  end

  # Applies a single catalog Ingredient change and returns its serialized result hash.
  #
  # @param change [Hash]
  # @param status [String]
  # @param prefetched_by_id [Hash{Integer => Ingredient}]
  # @return [Hash]
  def apply_ingredient_change!(change, status:, prefetched_by_id:)
    ingredient = resolve_ingredient_for_change!(change, prefetched_by_id: prefetched_by_id)
    created = ingredient.previously_new_record?
    previous_status = ingredient.stock_status
    raw_qty = change["stock_quantity"].to_s.strip.presence
    quantity = (ingredient.pantry_staple? || status == "out_of_stock") ? nil : raw_qty&.slice(0, 120)
    ingredient.update_stock!(status: status, quantity: quantity)

    {
      item_type: "ingredient",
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

  # Applies a single ad-hoc PantryItem change without touching the Ingredient catalog.
  #
  # @param change [Hash]
  # @param status [String]
  # @param prefetched_by_id [Hash{Integer => PantryItem}]
  # @return [Hash]
  def apply_ad_hoc_change!(change, status:, prefetched_by_id:)
    item = resolve_pantry_item_for_change!(change, prefetched_by_id: prefetched_by_id)
    created = item.previously_new_record?
    previous_status = created ? "out_of_stock" : item.stock_status
    raw_qty = change["stock_quantity"].to_s.strip.presence
    quantity = status == "out_of_stock" ? nil : raw_qty&.slice(0, 120)
    item.update_stock!(status: status, quantity: quantity)

    {
      item_type: "ad_hoc",
      pantry_item_id: item.id,
      ingredient_id: nil,
      name: item.name,
      supermarket_section: nil,
      pantry_staple: false,
      stock_status: item.stock_status,
      stock_quantity: item.stock_quantity,
      previous_status: previous_status,
      created: created
    }
  end

  # Finds or creates the PantryItem referenced by a sanitized ad-hoc change.
  #
  # @param change [Hash]
  # @param prefetched_by_id [Hash{Integer => PantryItem}]
  # @return [PantryItem]
  def resolve_pantry_item_for_change!(change, prefetched_by_id: {})
    if change["pantry_item_id"].present?
      pantry_item_id = change["pantry_item_id"].to_i
      found = prefetched_by_id[pantry_item_id] || PantryItem.find_by(id: pantry_item_id)
      return found if found
    end

    PantryItem.find_or_create_normalized!(
      name: change["name"].to_s.strip.slice(0, 120),
      stock_status: change["stock_status"].to_s
    )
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

  # Transactionally persists user/assistant messages, auto-applies eligible high-confidence
  # existing catalog ingredient updates with before/after snapshots, and stages remaining
  # changes into session.pending_pantry_changes.
  #
  # @param session [AiChatSession]
  # @param user_text [String]
  # @param reply [String]
  # @param sanitized_changes [Array<Hash>]
  # @param auto_apply_enabled [Boolean]
  # @return [Hash]
  def persist_turn_changes!(session:, user_text:, reply:, sanitized_changes:, auto_apply_enabled:)
    deduped_changes = merge_pending_changes([], Array(sanitized_changes))
    auto_candidates, review_changes = if auto_apply_enabled
                                        deduped_changes.partition { |change| auto_applicable_change?(change) }
    else
                                        [ [], deduped_changes ]
    end

    assistant_message = nil
    merged_pending = nil

    ActiveRecord::Base.transaction do
      session.with_lock do
        applied_items, fallback_changes = apply_auto_changes_with_snapshots!(auto_candidates)
        all_review_changes = fallback_changes + review_changes

        applied_ingredient_ids = applied_items.map { |item| item["ingredient_id"].to_i }.to_set
        remaining_existing = Array(session.pending_pantry_changes).reject do |pending_item|
          pending_item.is_a?(Hash) &&
            !ad_hoc_change?(pending_item) &&
            pending_item["ingredient_id"].present? &&
            applied_ingredient_ids.include?(pending_item["ingredient_id"].to_i)
        end

        merged_pending = merge_pending_changes(remaining_existing, all_review_changes)
        applied_batch = if applied_items.any?
                          {
                            "applied_at" => Time.current.iso8601(6),
                            "undone_at" => nil,
                            "items" => applied_items
                          }
        else
                          {}
        end

        session.ai_chat_messages.create!(role: "user", content: user_text)
        assistant_message = session.ai_chat_messages.create!(
          role: "assistant",
          content: reply.presence || I18n.t("ai_chat_sessions.pantry.default_reply"),
          pantry_applied_batch: applied_batch
        )
        session.update!(pending_pantry_changes: merged_pending)
      end
    end

    { assistant_message: assistant_message, pending_changes: merged_pending }
  end

  # Checks whether a sanitized change qualifies for safe auto-apply (existing catalog ingredient + high confidence).
  #
  # @param change [Hash]
  # @return [Boolean]
  def auto_applicable_change?(change)
    change.is_a?(Hash) &&
      !ad_hoc_change?(change) &&
      change["is_new"] == false &&
      change["ingredient_id"].present? &&
      change["confidence"] == "high" &&
      Ingredient::STOCK_STATUSES.include?(change["stock_status"].to_s)
  end

  # Locks and updates eligible existing catalog ingredients, capturing exact previous-state snapshots.
  # Any change whose ingredient was concurrently deleted is returned as a fallback for manual confirmation.
  #
  # @param candidates [Array<Hash>]
  # @return [Array(Array<Hash>, Array<Hash>)] [applied_items, fallback_changes]
  def apply_auto_changes_with_snapshots!(candidates)
    deduped = merge_pending_changes([], candidates)
    return [ [], [] ] if deduped.empty?

    target_ids = deduped.filter_map { |c| c["ingredient_id"].presence&.to_i }.uniq.sort
    locked_by_id = Ingredient.where(id: target_ids).order(:id).lock.index_by(&:id)

    applied_items = []
    fallback_changes = []

    deduped.each do |change|
      ingredient = locked_by_id[change["ingredient_id"].to_i]
      unless ingredient
        fallback_changes << change.merge("ingredient_id" => nil, "is_new" => true, "confidence" => "low")
        next
      end

      before_status = ingredient.stock_status
      before_quantity = ingredient.stock_quantity
      before_updated_at = ingredient.stock_updated_at

      status = change["stock_status"].to_s
      raw_qty = change["stock_quantity"].to_s.strip.presence
      quantity = (ingredient.pantry_staple? || status == "out_of_stock") ? nil : raw_qty&.slice(0, 120)
      ingredient.update_stock!(status: status, quantity: quantity)

      applied_items << {
        "ingredient_id" => ingredient.id,
        "name" => ingredient.name,
        "supermarket_section" => ingredient.supermarket_section,
        "pantry_staple" => ingredient.pantry_staple?,
        "before" => {
          "stock_status" => before_status,
          "stock_quantity" => before_quantity,
          "stock_updated_at" => before_updated_at&.iso8601(6)
        },
        "after" => {
          "stock_status" => ingredient.stock_status,
          "stock_quantity" => ingredient.stock_quantity,
          "stock_updated_at" => ingredient.stock_updated_at&.iso8601(6)
        }
      }
    end

    [ applied_items, fallback_changes ]
  end

  # Verifies that an ingredient has not been manually modified since the auto-apply snapshot.
  #
  # @param ingredient [Ingredient]
  # @param snapshot [Hash]
  # @return [Boolean]
  def ingredient_matches_snapshot?(ingredient, snapshot)
    ingredient.stock_status == snapshot["stock_status"].to_s &&
      ingredient.stock_quantity.presence == snapshot["stock_quantity"].presence &&
      timestamps_match?(ingredient.stock_updated_at, snapshot["stock_updated_at"])
  end

  # Compares a persisted timestamp against an ISO8601 snapshot string within 1ms tolerance.
  #
  # @param current_time [ActiveSupport::TimeWithZone, Time, nil]
  # @param snapshot_iso [String, nil]
  # @return [Boolean]
  def timestamps_match?(current_time, snapshot_iso)
    return current_time.nil? if snapshot_iso.blank?
    return false if current_time.nil?

    parsed = Time.zone.parse(snapshot_iso.to_s)
    return false if parsed.nil?

    (current_time.to_r - parsed.to_r).abs < Rational(1, 1000)
  rescue ArgumentError
    false
  end
end
