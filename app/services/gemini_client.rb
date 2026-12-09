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

  DISCUSSION_SCHEMA = {
    type: "OBJECT",
    properties: {
      reply: {
        type: "STRING",
        description: "Short, friendly conversational reply in Spanish asking 1-2 clarifying questions or confirming shortlisted dishes."
      },
      new_dishes: {
        type: "ARRAY",
        description: "New dishes with their ingredients to be created in the catalog if they do not exist yet.",
        items: NEW_DISH_ITEM_SCHEMA
      },
      shortlisted_dish_ids: {
        type: "ARRAY",
        description: "IDs of existing catalog dishes agreed upon or shortlisted during the conversation.",
        items: { type: "INTEGER" }
      },
      shortlisted_new_dish_names: {
        type: "ARRAY",
        description: "Names of newly proposed dishes shortlisted during the conversation.",
        items: { type: "STRING" }
      },
      ready_to_generate: {
        type: "BOOLEAN",
        description: "True when enough household preferences or dishes have been discussed to generate a solid weekly menu."
      }
    },
    required: %w[reply new_dishes shortlisted_dish_ids ready_to_generate]
  }.freeze

  RESPONSE_SCHEMA = {
    type: "OBJECT",
    properties: {
      reply: {
        type: "STRING",
        description: "Conversational response in Spanish explaining the menu proposal, new dishes, or answering the user."
      },
      new_dishes: {
        type: "ARRAY",
        description: "New dishes with their ingredients to be created in the catalog if they do not exist yet.",
        items: NEW_DISH_ITEM_SCHEMA
      },
      meal_plan: {
        type: "ARRAY",
        description: "Proposed weekly schedule using existing dish IDs or new dish names.",
        items: {
          type: "OBJECT",
          properties: {
            day: { type: "STRING" },
            lunch_dish_id: { type: "INTEGER", nullable: true },
            dinner_dish_id: { type: "INTEGER", nullable: true },
            lunch_new_dish_name: { type: "STRING", nullable: true },
            dinner_new_dish_name: { type: "STRING", nullable: true }
          },
          required: %w[day]
        }
      }
    },
    required: %w[reply new_dishes meal_plan]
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

  # Sends the conversation history and system instruction to Gemini in Phase 1 (Discussion)
  # using DISCUSSION_SCHEMA (no meal_plan) and parses the structured JSON response.
  #
  # @param system_instruction [String] System prompt containing dish catalog, shortlist, and planning context.
  # @param messages [Array<Hash>] Array of message hashes with :role ("user" or "assistant") and :content.
  # @return [Hash] Parsed hash with :reply, :new_dishes, :shortlisted_dish_ids, :shortlisted_new_dish_names, and :ready_to_generate.
  # @raise [ConfigurationError] if GEMINI_API_KEY is not configured.
  # @raise [ApiError] if the HTTP request fails or returns malformed output.
  def generate_discussion_response(system_instruction:, messages:)
    payload_json = build_request_body(system_instruction, messages, DISCUSSION_SCHEMA).to_json
    parsed = execute_structured_request(payload_json)

    {
      reply: parsed["reply"].to_s,
      new_dishes: Array(parsed["new_dishes"]),
      shortlisted_dish_ids: Array(parsed["shortlisted_dish_ids"]).map(&:to_i),
      shortlisted_new_dish_names: Array(parsed["shortlisted_new_dish_names"]).map(&:to_s),
      ready_to_generate: ActiveModel::Type::Boolean.new.cast(parsed["ready_to_generate"]) || false
    }
  end

  # Sends the conversation history and system instruction to Gemini and parses the structured JSON response.
  # Automatically falls back across the active profile's fallback models if a model returns HTTP 404/429/5xx.
  #
  # @param system_instruction [String] System prompt containing dish catalog and planning parameters.
  # @param messages [Array<Hash>] Array of message hashes with :role ("user" or "assistant") and :content.
  # @return [Hash] Parsed hash with :reply (String), :new_dishes (Array<Hash>), and :meal_plan (Array<Hash>).
  # @raise [ConfigurationError] if GEMINI_API_KEY is not configured.
  # @raise [ApiError] if the HTTP request fails or returns malformed output.
  def generate_plan_response(system_instruction:, messages:)
    payload_json = build_request_body(system_instruction, messages, RESPONSE_SCHEMA).to_json
    parsed = execute_structured_request(payload_json)

    {
      reply: parsed["reply"].to_s,
      new_dishes: Array(parsed["new_dishes"]),
      meal_plan: Array(parsed["meal_plan"])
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
  def build_request_body(system_instruction, messages, schema = RESPONSE_SCHEMA)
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

    JSON.parse(text_payload.to_s.dup.force_encoding(Encoding::UTF_8))
  end
end
