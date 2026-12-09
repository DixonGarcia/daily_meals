# API controller for hands-free pantry inventory inspection and voice/text webhooks.
# Authenticates via Bearer ApiKey (inherited from Api::V1::BaseController) and keeps
# all JSON keys strictly in English while storing culinary data in Spanish.
class Api::V1::PantryController < Api::V1::BaseController
  # Allowed values for the optional GET /api/v1/pantry?status= filter.
  VALID_STATUS_FILTERS = %w[in_stock low out_of_stock all].freeze

  # Allowed non-audio Content-Type headers for POST /api/v1/pantry.
  ALLOWED_NON_AUDIO_MEDIA_TYPES = %w[
    application/json
    multipart/form-data
    application/x-www-form-urlencoded
  ].freeze

  rate_limit to: 15,
             within: 5.minutes,
             only: :create,
             by: -> { "api_key:#{@api_key&.id || request.remote_ip}" },
             with: -> {
               render json: { error: "Rate limit exceeded. Try again later." }, status: :too_many_requests
             }

  # GET /api/v1/pantry
  # Returns current household pantry inventory and summary counts.
  #
  # @return [void]
  def show
    status_filter = params[:status].to_s.strip
    if status_filter.present? && !VALID_STATUS_FILTERS.include?(status_filter)
      return render json: { error: "Invalid status filter. Allowed: #{VALID_STATUS_FILTERS.join(', ')}." },
                    status: :unprocessable_content
    end

    active_items, items = load_pantry_items(status_filter)
    ordered_items = items.sort_by { |ing| [ Ingredient::SECTIONS.index(ing.supermarket_section) || Ingredient::SECTIONS.length, ing.name.downcase ] }

    render json: {
      updated_at: Time.current.iso8601,
      counts: {
        in_stock: active_items.count(&:in_stock?),
        low: active_items.count(&:low_stock?),
        stale_perishables: active_items.count(&:stale_perishable?)
      },
      items: ordered_items.map { |ing| serialize_ingredient(ing) }
    }, status: :ok
  end

  # POST /api/v1/pantry
  # Accepts natural-language text or <= 2 MB audio (JSON Base64, multipart/form-data, or raw audio/*)
  # and either applies changes immediately (mode: "apply", default) or queues them for HITL review (mode: "queue").
  #
  # @return [void]
  def create
    result = process_webhook_request!
    http_status = result[:mode] == "queue" ? :accepted : :ok
    render json: result, status: http_status
  rescue ActionDispatch::Http::Parameters::ParseError
    render json: { error: "Malformed JSON payload." }, status: :bad_request
  rescue PantryWebhookService::PayloadTooLargeError => e
    render json: { error: e.message }, status: :content_too_large
  rescue PantryWebhookService::UnsupportedMediaTypeError => e
    render json: { error: e.message }, status: :unsupported_media_type
  rescue PantryWebhookService::InvalidPayloadError => e
    render json: { error: e.message }, status: :unprocessable_content
  rescue GeminiClient::ApiError
    render json: { error: "Upstream AI service error. Please try again later." }, status: :bad_gateway
  rescue GeminiClient::ConfigurationError
    render json: { error: "AI service is not configured." }, status: :service_unavailable
  end

  private

  # Dispatches the incoming POST payload to PantryWebhookService based on Content-Type.
  #
  # @return [Hash]
  def process_webhook_request!
    media_type = request.media_type.to_s.downcase
    service = PantryWebhookService.new

    if media_type.start_with?("audio/")
      if request.content_length.to_i > PantryWebhookService::MAX_AUDIO_BYTES
        raise PantryWebhookService::PayloadTooLargeError,
              "Audio exceeds maximum size of #{PantryWebhookService::MAX_AUDIO_BYTES} bytes."
      end

      return service.process!(
        audio_bytes: read_bounded_request_body,
        audio_mime_type: request.content_type,
        mode: request.query_parameters["mode"] || "apply"
      )
    end

    if media_type.present? && !ALLOWED_NON_AUDIO_MEDIA_TYPES.include?(media_type)
      raise PantryWebhookService::UnsupportedMediaTypeError, "Unsupported Content-Type: #{media_type}."
    end

    permitted = webhook_params
    service.process!(
      text: permitted[:text],
      audio_upload: permitted[:audio],
      audio_base64: permitted[:audio_base64],
      audio_mime_type: permitted[:audio_mime_type],
      mode: permitted[:mode].presence || request.query_parameters["mode"] || "apply"
    )
  end

  # Extracts permitted webhook parameters for JSON and multipart/form-data requests.
  #
  # @return [ActionController::Parameters]
  def webhook_params
    params.permit(:text, :audio, :audio_base64, :audio_mime_type, :mode)
  end

  # Reads at most MAX_AUDIO_BYTES + 1 bytes from the raw request body to guard chunked uploads.
  #
  # @return [String]
  def read_bounded_request_body
    body = request.body
    body.rewind if body.respond_to?(:rewind)
    body.read(PantryWebhookService::MAX_AUDIO_BYTES + 1).to_s
  end

  # Loads active pantry items and the filtered result list while avoiding duplicate queries for status=all.
  #
  # @param status_filter [String]
  # @return [Array(Array<Ingredient>, Array<Ingredient>)] [active_items, filtered_items]
  def load_pantry_items(status_filter)
    if status_filter == "all"
      all_items = Ingredient.all.to_a
      return [ all_items.select(&:available_at_home?), all_items ]
    end

    active_items = Ingredient.in_pantry.to_a
    filtered = case status_filter
    when ""
      active_items
    when "in_stock"
      active_items.select(&:in_stock?)
    when "low"
      active_items.select(&:low_stock?)
    when "out_of_stock"
      Ingredient.where(stock_status: "out_of_stock").to_a
    end

    [ active_items, filtered ]
  end

  # Serializes an Ingredient into an English-key hash with Spanish culinary data.
  #
  # @param ingredient [Ingredient]
  # @return [Hash]
  def serialize_ingredient(ingredient)
    {
      id: ingredient.id,
      name: ingredient.name,
      supermarket_section: ingredient.supermarket_section,
      pantry_staple: ingredient.pantry_staple?,
      stock_status: ingredient.stock_status,
      stock_quantity: ingredient.stock_quantity,
      stock_updated_at: ingredient.stock_updated_at&.iso8601,
      stale: ingredient.stale_perishable?
    }
  end
end
