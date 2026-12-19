require "net/http"
require "uri"
require "json"
require "base64"

# HTTP client for interacting with the Google Gemini REST API using Structured Outputs.
# Supports dual-model routing (:menu profile for full Flash weekly planning, :lite profile
# for Flash-Lite pantry extraction, multimodal voice notes, and dish ingredient autocomplete).
# Reads credentials strictly from server-side environment variables.
class GeminiClient
  class ConfigurationError < StandardError; end
  class ApiError < StandardError; end

  API_BASE_URL = "https://generativelanguage.googleapis.com/v1beta/models".freeze
  DEFAULT_MENU_MODEL = "gemini-2.5-flash".freeze
  DEFAULT_PANTRY_MODEL = "gemini-3.1-flash-lite".freeze
  DEFAULT_MODEL = DEFAULT_MENU_MODEL

  MENU_FALLBACK_MODELS = %w[
    gemini-2.5-flash
    gemini-flash-latest
    gemini-3.1-flash-lite
    gemini-flash-lite-latest
  ].freeze

  LITE_FALLBACK_MODELS = %w[
    gemini-3.1-flash-lite
    gemini-flash-lite-latest
    gemini-2.5-flash
    gemini-flash-latest
  ].freeze

  FALLBACK_MODELS = MENU_FALLBACK_MODELS
  RETRYABLE_STATUS_CODES = %w[404 429 500 502 503].freeze

  MODEL_ALIASES = {
    "gemini-3.1-flash" => "gemini-3.1-flash-lite"
  }.freeze

  INGREDIENT_ITEM_SCHEMA = {
    type: "OBJECT",
    properties: {
      name: { type: "STRING" },
      supermarket_section: { type: "STRING" },
      suggested_quantity: { type: "STRING" }
    },
    required: %w[name supermarket_section suggested_quantity]
  }.freeze

  NEW_DISH_ITEM_SCHEMA = {
    type: "OBJECT",
    properties: {
      id: {
        type: "STRING",
        nullable: true,
        description: "Stable ID of an existing proposed new dish (e.g. 'new_1') when editing it in place; null when introducing a brand-new dish."
      },
      name: { type: "STRING" },
      categories: {
        type: "ARRAY",
        description: "One or more applicable meal categories from: Breakfast, Lunch, Dinner, Snack, Other.",
        items: { type: "STRING" }
      },
      category: { type: "STRING" },
      ingredients: {
        type: "ARRAY",
        items: INGREDIENT_ITEM_SCHEMA
      }
    },
    required: %w[name categories ingredients]
  }.freeze

  INTENTS = AiChatMessage::INTENTS

  PROPOSED_CHANGE_ITEM_SCHEMA = {
    type: "OBJECT",
    properties: {
      change_id: {
        type: "STRING",
        nullable: true,
        description: "Stable row ID (e.g. 'chg-2026-12-15-dinner') when refining an existing row in place."
      },
      date: {
        type: "STRING",
        description: "ISO-8601 date (YYYY-MM-DD) strictly within HORIZON_CALENDAR (today through next week's Sunday)."
      },
      slot: {
        type: "STRING",
        enum: %w[lunch dinner],
        description: "Meal slot: 'lunch' (Almuerzo) or 'dinner' (Cena)."
      },
      dish_id: {
        type: "INTEGER",
        nullable: true,
        description: "Existing catalog dish ID from DISH_CATALOG, or null when proposing a new dish."
      },
      new_dish_id: {
        type: "STRING",
        nullable: true,
        description: "Stable ID of a newly proposed dish in new_dishes (e.g. 'new_1')."
      },
      new_dish_name: {
        type: "STRING",
        nullable: true,
        description: "Exact Spanish name of a newly proposed dish defined in new_dishes when dish_id is null."
      },
      entry_type: {
        type: "STRING",
        nullable: true,
        enum: %w[dish exception],
        description: "Slot entry type: 'dish' for a normal meal (default), or 'exception' when the household is not cooking (e.g. eating out or delivery)."
      },
      exception_kind: {
        type: "STRING",
        nullable: true,
        enum: MealPlan::EXCEPTION_KINDS,
        description: "Required when entry_type is 'exception': 'eating_out' (Fuera de casa), 'delivery' (Pedido), or 'other' (Sin cocinar)."
      },
      exception_label: {
        type: "STRING",
        nullable: true,
        description: "Short Spanish calendar label for an exception slot (e.g. 'Fuera de casa', 'Pedido · Pizza')."
      }
    },
    required: %w[date slot]
  }.freeze

  RULE_ITEM_SCHEMA = {
    type: "OBJECT",
    properties: {
      action: {
        type: "STRING",
        nullable: true,
        enum: %w[add remove],
        description: "Whether to 'add' (default) or 'remove' an active conversation rule."
      },
      rule_id: {
        type: "STRING",
        nullable: true,
        description: "Existing rule ID from ACTIVE_CONVERSATION_RULES when action is 'remove'."
      },
      kind: {
        type: "STRING",
        nullable: true,
        enum: ConversationRuleManager::RULE_KINDS,
        description: "Conversation rule kind: 'day_exception' for a specific day/slot not cooking, or 'week_constraint' for a week-wide restriction (e.g. no pork)."
      },
      scope: {
        type: "STRING",
        nullable: true,
        enum: %w[temporary permanent],
        description: "Whether the constraint applies only temporarily ('temporary') or permanently to household diet ('permanent')."
      },
      date: {
        type: "STRING",
        nullable: true,
        description: "ISO-8601 date (YYYY-MM-DD) within HORIZON_CALENDAR for day_exception rules."
      },
      slot: {
        type: "STRING",
        nullable: true,
        enum: ConversationRuleManager::EXCEPTION_SLOTS,
        description: "Affected slot for day_exception: 'all_day', 'lunch', or 'dinner'."
      },
      exception_kind: {
        type: "STRING",
        nullable: true,
        enum: MealPlan::EXCEPTION_KINDS,
        description: "Exception category for day_exception: 'eating_out', 'delivery', or 'other'."
      },
      label: {
        type: "STRING",
        nullable: true,
        description: "Short Spanish chip/calendar label (e.g. 'Fuera de casa', 'Pedido · Pizza', 'Sin cerdo')."
      },
      text: {
        type: "STRING",
        description: "Concise Spanish summary of the meal preference, exception, or constraint."
      }
    },
    required: %w[text]
  }.freeze

  PROFILE_SUGGESTION_ITEM_SCHEMA = {
    type: "OBJECT",
    properties: {
      kind: {
        type: "STRING",
        enum: HouseholdSetting::PROFILE_SUGGESTION_KINDS,
        description: "Lasting preference kind: 'allergy' (strict rule, e.g. camarón), 'dislike' (e.g. pollo con huesos), or 'preparation' (e.g. el pescado solo al horno o frito)."
      },
      text: {
        type: "STRING",
        description: "Concise Spanish description of the lasting preference WITHOUT prefix (e.g. 'camarón', 'pollo con huesos', 'el pescado solo al horno o frito')."
      }
    },
    required: %w[kind text]
  }.freeze

  INTENT_CHAT_SCHEMA = {
    type: "OBJECT",
    properties: {
      intent: {
        type: "STRING",
        enum: INTENTS,
        description: "Detected user intent from free text."
      },
      proposal_action: {
        type: "STRING",
        nullable: true,
        enum: %w[create_new refine_in_place keep_unchanged],
        description: "How this turn affects the active proposal: 'refine_in_place' to update existing rows/new dishes in place, 'keep_unchanged' for minor-ingredient notes on catalog dishes or chat-only turns, 'create_new' only when replacing the entire proposal."
      },
      reply: {
        type: "STRING",
        description: "Friendly, concise Spanish reply. Always echo the exact resolved Spanish date (e.g. 'Martes 15 dic') whenever acting on or clarifying a date. Never claim you saved, added, or recorded an allergy, dislike, or preparation preference in the diet profile — emitting profile_suggestions only leaves them pending user confirmation in the card below."
      },
      needs_clarification: {
        type: "BOOLEAN",
        description: "True ONLY when required information (e.g. slot or scope) is missing and you are asking a clarifying question with proposed_changes: []. Must be false whenever emitting proposed_changes."
      },
      quick_replies: {
        type: "ARRAY",
        description: "2-4 concise Spanish quick-reply chip labels (slot options, scope options, or 2-3 suggestions for today). Must be empty [] whenever emitting proposed_changes.",
        items: { type: "STRING" }
      },
      proposed_changes: {
        type: "ARRAY",
        description: "Date-anchored slot proposals within the 2-week horizon. Must be empty when needs_clarification is true or intent is ask_today, clarify_ambiguous, or decline_out_of_horizon.",
        items: PROPOSED_CHANGE_ITEM_SCHEMA
      },
      new_dishes: {
        type: "ARRAY",
        description: "New dishes with single-serving ingredients to create if referenced by proposed_changes.",
        items: NEW_DISH_ITEM_SCHEMA
      },
      rules: {
        type: "ARRAY",
        description: "Optional temporary or permanent household meal preferences mentioned by the owner.",
        items: RULE_ITEM_SCHEMA
      },
      profile_suggestions: {
        type: "ARRAY",
        description: "Optional lasting household diet preferences (allergy, dislike, preparation) stated by the owner to offer saving once to the diet profile. Emitting items here does NOT save them — they remain pending until the owner taps 'Sí, guardar' (and confirms allergies) in the card. MUST be empty for one-off situations ('hoy no tengo...', 'esta semana sin...').",
        items: PROFILE_SUGGESTION_ITEM_SCHEMA
      },
      out_of_horizon_requests: {
        type: "ARRAY",
        description: "Optional list of requested dates (prefer ISO-8601 YYYY-MM-DD, e.g. '2026-12-28') that fell outside HORIZON_CALENDAR and were omitted when proposing valid in-horizon dates.",
        items: { type: "STRING" }
      }
    },
    required: %w[intent reply needs_clarification quick_replies proposed_changes new_dishes rules profile_suggestions]
  }.freeze

  DISH_SUGGESTION_SCHEMA = {
    type: "OBJECT",
    properties: {
      categories: {
        type: "ARRAY",
        description: "One or more meal categories from: Breakfast, Lunch, Dinner, Snack, Other.",
        items: { type: "STRING" }
      },
      category: { type: "STRING" },
      ingredients: {
        type: "ARRAY",
        items: INGREDIENT_ITEM_SCHEMA
      }
    },
    required: %w[categories ingredients]
  }.freeze

  PANTRY_CHANGE_ITEM_SCHEMA = {
    type: "OBJECT",
    properties: {
      item_type: {
        type: "STRING",
        enum: %w[ingredient ad_hoc],
        description: "Classification: 'ingredient' for reusable catalog cooking ingredients, or 'ad_hoc' for cooked leftovers, prepared sauces, or one-off fridge items."
      },
      ingredient_id: { type: "INTEGER", nullable: true },
      pantry_item_id: { type: "INTEGER", nullable: true },
      name: { type: "STRING" },
      supermarket_section: { type: "STRING" },
      pantry_staple: { type: "BOOLEAN" },
      stock_status: { type: "STRING" },
      stock_quantity: { type: "STRING", nullable: true },
      confidence: {
        type: "STRING",
        enum: %w[high low],
        description: "Match confidence: 'high' only when clearly matching an exact existing catalog ingredient_id; 'low' when uncertain, ambiguous, creating a new ingredient, or ad_hoc."
      }
    },
    required: %w[item_type name supermarket_section pantry_staple stock_status confidence]
  }.freeze

  PANTRY_UPDATE_SCHEMA = {
    type: "OBJECT",
    properties: {
      reply: {
        type: "STRING",
        description: "Friendly, concise Spanish reply summarizing proposed inventory changes or asking a brief follow-up."
      },
      transcript: {
        type: "STRING",
        nullable: true,
        description: "Clean Spanish transcription of the user's audio when audio was provided; null for text turns."
      },
      changes: {
        type: "ARRAY",
        description: "Structured inventory changes proposed for explicit user confirmation.",
        items: PANTRY_CHANGE_ITEM_SCHEMA
      }
    },
    required: %w[reply changes]
  }.freeze

  attr_reader :model, :profile

  # Initializes the GeminiClient with server-side credentials and model profile.
  #
  # @param api_key [String, nil] Optional override for GEMINI_API_KEY.
  # @param model [String, nil] Optional override for target model name.
  # @param profile [Symbol] Routing profile (:menu for full Flash, :lite for Flash-Lite).
  def initialize(api_key: nil, model: nil, profile: :menu)
    @api_key = api_key.nil? ? ENV["GEMINI_API_KEY"].to_s : api_key.to_s
    @profile = profile.to_sym == :lite ? :lite : :menu

    raw_model = if model.present?
                  model.to_s
    elsif @profile == :lite
                  (ENV["GEMINI_PANTRY_MODEL"].presence || DEFAULT_PANTRY_MODEL).to_s
    else
                  (ENV["GEMINI_MODEL"].presence || DEFAULT_MENU_MODEL).to_s
    end

    cleaned = raw_model.sub(/\Amodels\//, "").strip
    @model = MODEL_ALIASES.fetch(cleaned, cleaned)
  end

  # Sends the conversation history and intent-driven system instruction to Gemini using
  # INTENT_CHAT_SCHEMA and parses the structured JSON response.
  # Automatically falls back across the active profile's fallback models on HTTP 404/429/5xx.
  #
  # @param system_instruction [String] System prompt containing horizon calendar, catalog, pantry, and rules.
  # @param messages [Array<Hash>] Array of message hashes with :role ("user" or "assistant") and :content.
  # @return [Hash] Parsed hash with :intent, :reply, :needs_clarification, :quick_replies, :proposed_changes, :new_dishes, :rules, :profile_suggestions, and :out_of_horizon_requests.
  # @raise [ConfigurationError] if GEMINI_API_KEY is not configured.
  # @raise [ApiError] if the HTTP request fails or returns malformed output.
  def generate_intent_response(system_instruction:, messages:)
    payload_json = build_request_body(system_instruction, messages, INTENT_CHAT_SCHEMA).to_json
    parsed = execute_structured_request(payload_json)

    {
      intent: parsed["intent"].to_s,
      proposal_action: parsed["proposal_action"].to_s.strip.presence,
      reply: parsed["reply"].to_s,
      needs_clarification: ActiveModel::Type::Boolean.new.cast(parsed["needs_clarification"]) || false,
      quick_replies: Array(parsed["quick_replies"]).map { |item| item.to_s.strip }.reject(&:blank?),
      proposed_changes: Array(parsed["proposed_changes"]),
      new_dishes: Array(parsed["new_dishes"]),
      rules: Array(parsed["rules"]),
      profile_suggestions: Array(parsed["profile_suggestions"]),
      out_of_horizon_requests: Array(parsed["out_of_horizon_requests"]).map { |item| item.to_s.strip }.reject(&:blank?)
    }
  end

  # Sends a pantry inventory text or multimodal audio turn to Gemini using PANTRY_UPDATE_SCHEMA.
  # Raw audio bytes are encoded inline in memory and never written to disk.
  #
  # @param system_instruction [String] System prompt containing EXISTING_INGREDIENTS and matching rules.
  # @param messages [Array<Hash>] Conversation history hashes with :role and :content.
  # @param audio_bytes [String, nil] Raw binary audio payload (<= 2 MB) for voice turns.
  # @param audio_mime_type [String, nil] Base MIME type of the audio (e.g. "audio/webm", "audio/mp4").
  # @return [Hash] Parsed hash with :reply (String), :transcript (String, nil), and :changes (Array<Hash>).
  # @raise [ConfigurationError] if GEMINI_API_KEY is not configured.
  # @raise [ApiError] if the HTTP request fails or returns malformed output.
  def generate_pantry_update(system_instruction:, messages:, audio_bytes: nil, audio_mime_type: nil)
    body = build_request_body(system_instruction, messages, PANTRY_UPDATE_SCHEMA)

    if audio_bytes.present? && audio_mime_type.present?
      audio_parts = [
        {
          text: "Escucha este audio de despensa, transcribe lo dicho en `transcript` y extrae los cambios de inventario en `changes`."
        },
        {
          inlineData: {
            mimeType: audio_mime_type,
            data: Base64.strict_encode64(audio_bytes)
          }
        }
      ]
      body[:contents] << { role: "user", parts: audio_parts }
    end

    parsed = execute_structured_request(body.to_json)

    {
      reply: parsed["reply"].to_s,
      transcript: parsed["transcript"].to_s.strip.presence,
      changes: Array(parsed["changes"])
    }
  end

  # Requests an AI-generated category and ingredient list for a given dish name.
  #
  # @param dish_name [String] The Spanish name of the dish.
  # @param existing_ingredients [Array<Hash>] Existing ingredients with :name and :supermarket_section.
  # @param diet_guidelines [String, nil] Optional household diet guidelines to honor when choosing ingredients.
  # @return [Hash] Hash with :category (String), :categories (Array<String>), and :ingredients (Array<Hash>).
  def suggest_dish_ingredients(dish_name:, existing_ingredients:, diet_guidelines: nil)
    guidelines_block = diet_guidelines.present? ? "\n      HOUSEHOLD_DIET_GUIDELINES:\n      #{diet_guidelines}\n" : ""

    system_instruction = <<~PROMPT
      You are the DailyMeals Culinary Assistant. Given a dish name in Spanish, suggest its applicable meal categories (one or more from: #{Dish::CATEGORIES.join(', ')}) and a practical list of supermarket ingredients with realistic quantities for 1 single serving (individual diet portion; the shopping list automatically multiplies by household size).
      - Include all applicable `categories` (e.g., if a dish works for both Lunch and Dinner, return ["Lunch", "Dinner"]).
      - Allowed `supermarket_section` values: #{Ingredient::SECTIONS.join(', ')}.
      - Whenever an ingredient matches one in EXISTING_INGREDIENTS below, reuse its exact `name` and `supermarket_section`.
      - All ingredient names and quantities must be in Spanish (e.g., "120g", "1 lata", "2 unidades").
      #{guidelines_block}
      EXISTING_INGREDIENTS:
      #{existing_ingredients.to_json}
    PROMPT

    messages = [ { role: "user", content: "Sugiere las categorías e ingredientes para el plato: #{dish_name}" } ]
    payload_json = build_request_body(system_instruction, messages, DISH_SUGGESTION_SCHEMA).to_json
    parsed = execute_structured_request(payload_json)

    cats = Array(parsed["categories"]).presence || [ parsed["category"] ].compact
    {
      categories: cats.map(&:to_s),
      category: cats.first.to_s,
      ingredients: Array(parsed["ingredients"])
    }
  end

  # Sends a multi-turn function-calling request to Gemini v1beta using `tools` / `functionDeclarations`.
  # Preserves the exact `candidates[0].content` (including `thoughtSignature` fields required by
  # Gemini 2.5/3 reasoning models) so callers can append it verbatim into subsequent turns.
  #
  # @param system_instruction [String] System prompt guiding the agent's tool-calling behavior.
  # @param contents [Array<Hash>] Gemini v1beta contents array (user, model, and functionResponse turns).
  # @param tool_declarations [Array<Hash>] Function declarations following Gemini's OpenAPI subset schema.
  # @param temperature [Float] Sampling temperature (defaults to 0.3 for deterministic tool use).
  # @param read_timeout [Integer] Per-attempt HTTP read timeout in seconds (defaults to 45).
  # @return [Hash] Hash containing :model, :text, :function_calls, :raw_model_content, and :usage.
  # @raise [ConfigurationError] if GEMINI_API_KEY is not configured.
  # @raise [ApiError] if the HTTP request fails or returns an empty/malformed candidate.
  def generate_with_tools(system_instruction:, contents:, tool_declarations:, temperature: 0.3, read_timeout: 45)
    payload = {
      systemInstruction: {
        parts: [ { text: system_instruction.to_s } ]
      },
      contents: contents,
      tools: [ { functionDeclarations: tool_declarations } ],
      generationConfig: {
        temperature: temperature
      }
    }

    raw_body, used_model = execute_raw_request(payload.to_json, read_timeout: read_timeout)
    parse_tool_response(raw_body, used_model)
  end

  private

  # Executes a raw generateContent request with profile-aware model fallback and returns [raw_body, model].
  #
  # @param payload_json [String]
  # @param read_timeout [Integer]
  # @return [Array(String, String)]
  def execute_raw_request(payload_json, read_timeout: 45)
    raise ConfigurationError, "GEMINI_API_KEY is missing" if @api_key.blank?

    fallback_chain = @profile == :lite ? LITE_FALLBACK_MODELS : MENU_FALLBACK_MODELS
    candidate_models = ([ @model ] + fallback_chain).uniq

    response = nil
    used_model = @model
    candidate_models.each do |candidate|
      used_model = candidate
      response = post_generate_content(candidate, payload_json, read_timeout: read_timeout)
      break unless RETRYABLE_STATUS_CODES.include?(response.code.to_s)
    end

    unless response.is_a?(Net::HTTPSuccess)
      raise ApiError, "Gemini API returned HTTP #{response.code}"
    end

    [ response.body, used_model ]
  rescue JSON::ParserError, SocketError, Timeout::Error, Errno::ECONNREFUSED,
         Errno::ECONNRESET, EOFError, OpenSSL::SSL::SSLError => e
    raise ApiError, e.message
  end

  # Executes a structured generation request with profile-aware model fallback and returns the parsed JSON Hash.
  #
  # @param payload_json [String]
  # @return [Hash]
  def execute_structured_request(payload_json)
    raw_body, = execute_raw_request(payload_json)
    parse_json_candidate(raw_body)
  rescue JSON::ParserError => e
    raise ApiError, e.message
  end

  # Parses a Gemini v1beta function-calling response, extracting text parts, functionCall parts,
  # preserved raw model content (with thoughtSignature), and token usage metadata.
  #
  # @param raw_body [String]
  # @param used_model [String]
  # @return [Hash]
  def parse_tool_response(raw_body, used_model)
    utf8_body = raw_body.to_s.dup.force_encoding(Encoding::UTF_8)
    outer = JSON.parse(utf8_body)
    content = outer.dig("candidates", 0, "content")
    parts = Array(content&.dig("parts"))
    raise ApiError, "Empty response candidate from Gemini" if parts.empty?

    text_parts = []
    function_calls = []

    parts.each do |part|
      if part["text"].present?
        text_parts << part["text"].to_s
      elsif part["functionCall"].is_a?(Hash)
        call = part["functionCall"]
        function_calls << {
          name: call["name"].to_s,
          args: call["args"].is_a?(Hash) ? call["args"] : {},
          thought_signature: part["thoughtSignature"]
        }
      end
    end

    usage_meta = outer["usageMetadata"] || {}
    {
      model: used_model,
      text: text_parts.join("\n").strip,
      function_calls: function_calls,
      raw_model_content: content,
      usage: {
        input_tokens: usage_meta["promptTokenCount"].to_i,
        output_tokens: usage_meta["candidatesTokenCount"].to_i
      }
    }
  rescue JSON::ParserError => e
    raise ApiError, e.message
  end

  # Executes the HTTPS POST request against the given Gemini model endpoint.
  #
  # @param target_model [String]
  # @param payload_json [String]
  # @param read_timeout [Integer]
  # @return [Net::HTTPResponse]
  def post_generate_content(target_model, payload_json, read_timeout: 45)
    uri = URI.parse("#{API_BASE_URL}/#{target_model}:generateContent")
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true
    http.open_timeout = [ 10, read_timeout.to_i ].min.clamp(1, 10)
    http.read_timeout = read_timeout.to_i.clamp(1, 45)

    request = Net::HTTP::Post.new(uri.request_uri)
    request["Content-Type"] = "application/json"
    request["x-goog-api-key"] = @api_key
    request.body = payload_json

    http.request(request)
  end

  # Builds the Gemini generateContent request payload with the specified structured output schema.
  #
  # @param system_instruction [String]
  # @param messages [Array<Hash>]
  # @param schema [Hash]
  # @return [Hash]
  def build_request_body(system_instruction, messages, schema = INTENT_CHAT_SCHEMA)
    contents = messages.map do |msg|
      role = msg[:role].to_s == "assistant" ? "model" : "user"
      {
        role: role,
        parts: [ { text: msg[:content].to_s } ]
      }
    end

    {
      systemInstruction: {
        parts: [ { text: system_instruction } ]
      },
      contents: contents,
      generationConfig: {
        temperature: 0.4,
        responseMimeType: "application/json",
        responseSchema: schema
      }
    }
  end

  # Extracts and parses the JSON text candidate from Gemini's response payload.
  #
  # @param raw_body [String]
  # @return [Hash]
  def parse_json_candidate(raw_body)
    utf8_body = raw_body.to_s.dup.force_encoding(Encoding::UTF_8)
    outer = JSON.parse(utf8_body)
    text_payload = outer.dig("candidates", 0, "content", "parts", 0, "text")
    raise ApiError, "Empty response candidate from Gemini" if text_payload.blank?

    parsed = JSON.parse(text_payload.to_s.dup.force_encoding(Encoding::UTF_8))
    raise ApiError, "Unexpected JSON structure from Gemini" unless parsed.is_a?(Hash)

    parsed
  end
end
