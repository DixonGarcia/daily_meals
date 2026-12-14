# Handles sending user messages (text in menu/pantry mode, or voice audio in pantry mode)
# to Gemini within an AiChatSession.
class AiChatMessagesController < ApplicationController
  rate_limit to: 15, within: 5.minutes, only: :create, with: -> {
    respond_to do |format|
      format.json { render json: { error: t("ai_chat_messages.controller.rate_limited") }, status: :too_many_requests }
      format.html { redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.rate_limited") }
    end
  }

  # POST /ai_chat_sessions/:ai_chat_session_id/ai_chat_messages
  # Dispatches either a menu-planning turn or a pantry text/voice turn.
  #
  # @return [void]
  def create
    chat_session = AiChatSession.find(params.expect(:ai_chat_session_id))

    if chat_session.pantry_mode?
      handle_pantry_message(chat_session)
    else
      handle_menu_message(chat_session)
    end
  end

  private

  # Processes a weekly menu planning conversational turn.
  #
  # @param chat_session [AiChatSession]
  # @return [void]
  def handle_menu_message(chat_session)
    session[:active_ai_chat_session_id] = chat_session.id

    msg_params = params.expect(
      ai_chat_message: %i[content days_scope include_lunch include_dinner avoid_repetition prioritize_pantry target_week]
    )

    content = msg_params[:content].to_s.strip
    if content.blank?
      redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.blank_message")
      return
    end

    parameters = {}
    if msg_params.key?(:days_scope) && msg_params[:days_scope].present?
      days_scope = msg_params[:days_scope].to_s
      parameters["days_scope"] = days_scope == "none" ? "weekdays" : days_scope
    end
    parameters["include_lunch"] = ActiveModel::Type::Boolean.new.cast(msg_params[:include_lunch]) if msg_params.key?(:include_lunch)
    parameters["include_dinner"] = ActiveModel::Type::Boolean.new.cast(msg_params[:include_dinner]) if msg_params.key?(:include_dinner)
    parameters["avoid_repetition"] = ActiveModel::Type::Boolean.new.cast(msg_params[:avoid_repetition]) if msg_params.key?(:avoid_repetition)
    parameters["prioritize_pantry"] = ActiveModel::Type::Boolean.new.cast(msg_params[:prioritize_pantry]) || false if msg_params.key?(:prioritize_pantry)

    AiCopilotService.new.converse!(
      session: chat_session,
      user_message: content,
      parameters: parameters,
      target_week: msg_params[:target_week]
    )

    redirect_to ai_chat_path
  rescue GeminiClient::ConfigurationError
    redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.missing_api_key")
  rescue GeminiClient::ApiError
    redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.api_error")
  end

  # Processes a pantry inventory text or multipart voice note turn.
  #
  # @param chat_session [AiChatSession]
  # @return [void]
  def handle_pantry_message(chat_session)
    session[:active_pantry_chat_session_id] = chat_session.id

    content = params[:ai_chat_message].present? ? params.expect(ai_chat_message: [ :content ])[:content].to_s.strip : ""
    audio_upload = params[:audio]

    if content.blank? && audio_upload.blank?
      render_pantry_error(t("ai_chat_messages.controller.blank_message"), status: :unprocessable_content)
      return
    end

    PantryCopilotService.new.converse!(
      session: chat_session,
      user_message: content.presence,
      audio_upload: audio_upload
    )

    respond_to do |format|
      format.json { render json: { ok: true, redirect_url: ai_chat_path(mode: "pantry") }, status: :ok }
      format.html { redirect_to ai_chat_path(mode: "pantry") }
    end
  rescue PantryCopilotService::InvalidAudioError
    render_pantry_error(t("ai_chat_sessions.pantry.mic_invalid_audio"), status: :unprocessable_content)
  rescue GeminiClient::ConfigurationError
    render_pantry_error(t("ai_chat_messages.controller.missing_api_key"), status: :service_unavailable)
  rescue GeminiClient::ApiError
    render_pantry_error(t("ai_chat_messages.controller.api_error"), status: :bad_gateway)
  end

  # Renders a pantry message error in JSON or redirects back to pantry chat for HTML.
  #
  # @param message [String]
  # @param status [Symbol]
  # @return [void]
  def render_pantry_error(message, status:)
    respond_to do |format|
      format.json { render json: { ok: false, error: message }, status: status }
      format.html { redirect_to ai_chat_path(mode: "pantry"), alert: message }
    end
  end
end
