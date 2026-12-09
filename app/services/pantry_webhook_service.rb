require "base64"

# Processes hands-free pantry webhook updates (natural-language text or <= 2 MB audio)
# from external automation clients (Tasker, MacroDroid, Home Assistant) using
# PantryCopilotService and Gemini Flash-Lite routing.
class PantryWebhookService
  class InvalidPayloadError < StandardError; end
  class PayloadTooLargeError < StandardError; end
  class UnsupportedMediaTypeError < StandardError; end

  # Supported execution modes for POST /api/v1/pantry.
  ALLOWED_MODES = %w[apply queue].freeze

  # Maximum permitted raw audio size (2 MB).
  MAX_AUDIO_BYTES = PantryCopilotService::MAX_AUDIO_BYTES

  # Upper bound on Base64 string length for MAX_AUDIO_BYTES (checked before decoding).
  MAX_BASE64_BYTES = ((MAX_AUDIO_BYTES * 4) / 3) + 64

  # Maximum permitted text length to guard against abusive payloads.
  MAX_TEXT_LENGTH = 4_000

  # Initializes the webhook service with optional Gemini/Copilot collaborators.
  #
  # @param gemini_client [GeminiClient, nil] Optional GeminiClient instance (defaults to Flash-Lite profile).
  # @param copilot_service [PantryCopilotService, nil] Optional PantryCopilotService collaborator.
  def initialize(gemini_client: nil, copilot_service: nil)
    @copilot_service = copilot_service || PantryCopilotService.new(gemini_client: gemini_client)
  end

  # Extracts structured pantry changes from text or audio and either applies them atomically
  # to Ingredient and PantryItem records ("apply") or stages them in an active pantry AiChatSession ("queue").
  # Raw audio bytes are held only in memory for the Gemini request and discarded immediately.
  #
  # @param text [String, nil] Optional natural-language Spanish update.
  # @param audio_upload [ActionDispatch::Http::UploadedFile, #read, nil] Optional multipart audio upload.
  # @param audio_base64 [String, nil] Optional Base64-encoded audio payload.
  # @param audio_bytes [String, nil] Optional raw binary audio payload.
  # @param audio_mime_type [String, nil] Audio MIME type for base64 or raw binary payloads.
  # @param mode [String] Execution mode ("apply" or "queue").
  # @return [Hash] Structured English-key API response payload.
  # @raise [InvalidPayloadError] if inputs or mode are missing/invalid.
  # @raise [PayloadTooLargeError] if audio exceeds MAX_AUDIO_BYTES.
  # @raise [UnsupportedMediaTypeError] if audio MIME type is not allowlisted.
  def process!(text: nil, audio_upload: nil, audio_base64: nil, audio_bytes: nil, audio_mime_type: nil, mode: "apply")
    normalized_mode = mode.to_s.strip.downcase.presence || "apply"
    unless ALLOWED_MODES.include?(normalized_mode)
      raise InvalidPayloadError, "Invalid mode '#{mode}'. Allowed modes: #{ALLOWED_MODES.join(', ')}."
    end

    cleaned_text = normalize_text!(text)
    resolved_audio_bytes, resolved_mime_type = resolve_audio!(
      audio_upload: audio_upload,
      audio_base64: audio_base64,
      audio_bytes: audio_bytes,
      audio_mime_type: audio_mime_type
    )

    if cleaned_text.blank? && resolved_audio_bytes.nil?
      raise InvalidPayloadError, "Provide either text or an audio payload."
    end

    audio_provided = resolved_audio_bytes.present?
    extraction = @copilot_service.extract_pantry_update(
      user_message: cleaned_text,
      audio_bytes: resolved_audio_bytes,
      audio_mime_type: resolved_mime_type
    )
    resolved_audio_bytes = nil

    if normalized_mode == "apply"
      apply_extraction!(extraction)
    else
      queue_extraction!(extraction, cleaned_text: cleaned_text, audio_provided: audio_provided)
    end
  end

  private

  # Validates and trims optional text input.
  #
  # @param text [String, nil]
  # @return [String]
  # @raise [InvalidPayloadError] if text exceeds MAX_TEXT_LENGTH.
  def normalize_text!(text)
    cleaned = text.to_s.strip
    if cleaned.length > MAX_TEXT_LENGTH
      raise InvalidPayloadError, "Text exceeds maximum length of #{MAX_TEXT_LENGTH} characters."
    end

    cleaned
  end

  # Resolves audio from multipart upload, base64 string, or raw binary bytes.
  #
  # @return [Array(String, String), Array(nil, nil)]
  def resolve_audio!(audio_upload:, audio_base64:, audio_bytes:, audio_mime_type:)
    if audio_upload.present?
      extract_upload_audio!(audio_upload)
    elsif audio_base64.present?
      extract_base64_audio!(audio_base64, audio_mime_type)
    elsif !audio_bytes.nil?
      extract_raw_audio!(audio_bytes, audio_mime_type)
    else
      [ nil, nil ]
    end
  end

  # Validates and reads a multipart audio upload.
  #
  # @param upload [#read, #content_type, #size]
  # @return [Array(String, String)]
  def extract_upload_audio!(upload)
    raise InvalidPayloadError, "Invalid audio upload." unless upload.respond_to?(:read)

    mime = validate_audio_mime!(upload.respond_to?(:content_type) ? upload.content_type : nil)

    if upload.respond_to?(:size) && upload.size.to_i > MAX_AUDIO_BYTES
      raise PayloadTooLargeError, "Audio exceeds maximum size of #{MAX_AUDIO_BYTES} bytes."
    end

    upload.rewind if upload.respond_to?(:rewind)
    bytes = read_bounded_bytes(upload)
    validate_audio_bytes!(bytes)

    [ bytes, mime ]
  end

  # Reads at most MAX_AUDIO_BYTES + 1 bytes from an IO-like upload to prevent unbounded buffering.
  #
  # @param io [#read]
  # @return [String]
  def read_bounded_bytes(io)
    if io.method(:read).arity == 0
      io.read.to_s
    else
      io.read(MAX_AUDIO_BYTES + 1).to_s
    end
  end

  # Validates and decodes a Base64-encoded audio payload.
  #
  # @param raw_base64 [String]
  # @param raw_mime [String, nil]
  # @return [Array(String, String)]
  def extract_base64_audio!(raw_base64, raw_mime)
    mime = validate_audio_mime!(raw_mime)
    raw_string = raw_base64.to_s
    if raw_string.bytesize > (MAX_BASE64_BYTES * 2)
      raise PayloadTooLargeError, "Audio exceeds maximum size of #{MAX_AUDIO_BYTES} bytes."
    end

    cleaned = raw_string.gsub(/\s+/, "")
    raise InvalidPayloadError, "Audio payload is empty." if cleaned.empty?

    if cleaned.bytesize > MAX_BASE64_BYTES
      raise PayloadTooLargeError, "Audio exceeds maximum size of #{MAX_AUDIO_BYTES} bytes."
    end

    bytes = Base64.strict_decode64(cleaned)
    validate_audio_bytes!(bytes)

    [ bytes, mime ]
  rescue ArgumentError
    raise InvalidPayloadError, "Invalid Base64 audio payload."
  end

  # Validates raw binary audio bytes from an audio/* request body.
  #
  # @param raw_bytes [String]
  # @param raw_mime [String, nil]
  # @return [Array(String, String)]
  def extract_raw_audio!(raw_bytes, raw_mime)
    mime = validate_audio_mime!(raw_mime)
    bytes = raw_bytes.to_s
    validate_audio_bytes!(bytes)

    [ bytes, mime ]
  end

  # Normalizes and checks an audio MIME type against the allowlist.
  #
  # @param raw_mime [String, nil]
  # @return [String]
  # @raise [UnsupportedMediaTypeError]
  def validate_audio_mime!(raw_mime)
    normalized = PantryCopilotService.normalize_audio_mime_type(raw_mime)
    unless PantryCopilotService::ALLOWED_AUDIO_MIME_TYPES.include?(normalized)
      raise UnsupportedMediaTypeError, "Unsupported audio MIME type: #{normalized.presence || 'missing'}."
    end

    normalized
  end

  # Verifies audio byte payload is non-empty and within MAX_AUDIO_BYTES.
  #
  # @param bytes [String]
  # @return [void]
  # @raise [InvalidPayloadError, PayloadTooLargeError]
  def validate_audio_bytes!(bytes)
    raise InvalidPayloadError, "Audio payload is empty." if bytes.empty?
    raise PayloadTooLargeError, "Audio exceeds maximum size of #{MAX_AUDIO_BYTES} bytes." if bytes.bytesize > MAX_AUDIO_BYTES
  end

  # Applies extracted changes immediately inside a transaction and builds the English API response.
  #
  # @param extraction [Hash]
  # @return [Hash]
  def apply_extraction!(extraction)
    applied_changes = @copilot_service.apply_sanitized_changes!(extraction[:changes])

    {
      status: "applied",
      mode: "apply",
      transcript: extraction[:transcript],
      reply: extraction[:reply],
      applied_count: applied_changes.size,
      changes: applied_changes
    }
  end

  # Stages extracted changes in the active pantry AiChatSession for HITL confirmation.
  #
  # @param extraction [Hash]
  # @param cleaned_text [String]
  # @param audio_provided [Boolean]
  # @return [Hash]
  def queue_extraction!(extraction, cleaned_text:, audio_provided:)
    session = find_or_create_active_pantry_session!
    persisted_user_text = if audio_provided
                            transcript = extraction[:transcript].presence || I18n.t("ai_chat_sessions.pantry.voice_note_fallback")
                            "🎤 #{transcript}"
    else
                            cleaned_text
    end

    staged = @copilot_service.stage_changes!(
      session: session,
      user_text: persisted_user_text,
      reply: extraction[:reply],
      sanitized_changes: extraction[:changes]
    )

    {
      status: "queued",
      mode: "queue",
      session_id: session.id,
      review_url: pantry_review_url,
      transcript: extraction[:transcript],
      reply: extraction[:reply],
      pending_count: staged[:pending_changes].size,
      changes: format_queued_changes(extraction[:changes])
    }
  end

  # Builds the subpath-safe relative URL for reviewing queued pantry changes.
  #
  # @return [String]
  def pantry_review_url
    Rails.application.routes.url_helpers.ai_chat_path(mode: "pantry")
  end

  # Returns the most recently updated active pantry session, or creates one.
  #
  # @return [AiChatSession]
  def find_or_create_active_pantry_session!
    AiChatSession.pantry_mode.where(status: "active").order(updated_at: :desc).first ||
      AiChatSession.create!(title: I18n.t("ai_chat_sessions.pantry.default_title"), mode: "pantry")
  end

  # Formats sanitized pending changes with English symbol keys for JSON responses.
  #
  # @param changes [Array<Hash>]
  # @return [Array<Hash>]
  def format_queued_changes(changes)
    Array(changes).map do |change|
      formatted = {
        item_type: change["item_type"].presence || "ingredient",
        ingredient_id: change["ingredient_id"],
        name: change["name"],
        supermarket_section: change["supermarket_section"],
        pantry_staple: change["pantry_staple"],
        stock_status: change["stock_status"],
        stock_quantity: change["stock_quantity"],
        previous_status: change["previous_status"],
        created: change["is_new"] == true
      }
      formatted[:pantry_item_id] = change["pantry_item_id"] if change["item_type"] == "ad_hoc"
      formatted
    end
  end
end
