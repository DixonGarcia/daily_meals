# Handles sending user messages (text in menu/pantry mode, or voice audio in pantry mode)
# to Gemini within an AiChatSession.
class AiChatMessagesController < ApplicationController
  rate_limit to: 15, within: 5.minutes, only: :create, with: -> {
    respond_to do |format|
      format.html { redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.rate_limited") }
      format.json { render json: { ok: false, error: t("ai_chat_messages.controller.rate_limited") }, status: :too_many_requests }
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
      render_menu_error(t("ai_chat_messages.controller.blank_message"), status: :unprocessable_content)
      return
    end

    parameters = {}
    if msg_params.key?(:days_scope) && msg_params[:days_scope].present?
      raw_scope = msg_params[:days_scope].to_s
      normalized_scope = raw_scope == "none" ? "weekdays" : raw_scope
      parameters["days_scope"] = normalized_scope if %w[weekdays full_week].include?(normalized_scope)
    end

    boolean_type = ActiveModel::Type::Boolean.new
    %i[include_lunch include_dinner avoid_repetition prioritize_pantry].each do |flag|
      next unless msg_params.key?(flag)

      casted = boolean_type.cast(msg_params[flag])
      parameters[flag.to_s] = casted unless casted.nil?
    end

    AiCopilotService.new.converse!(
      session: chat_session,
      user_message: content,
      parameters: parameters,
      target_week: msg_params[:target_week]
    )

    respond_to do |format|
      format.html { redirect_to ai_chat_path }
      format.json { render json: menu_workspace_payload(chat_session.reload), status: :ok }
    end
  rescue GeminiClient::ConfigurationError
    render_menu_error(t("ai_chat_messages.controller.missing_api_key"), status: :service_unavailable)
  rescue GeminiClient::ApiError
    render_menu_error(t("ai_chat_messages.controller.api_error"), status: :bad_gateway)
  end

  # Builds the JSON response payload with server-rendered HTML fragments for an async menu turn.
  #
  # @param chat_session [AiChatSession]
  # @return [Hash]
  def menu_workspace_payload(chat_session)
    messages = chat_session.ai_chat_messages.to_a
    proposals = chat_session.ai_chat_proposals.to_a
    active_proposal = proposals.find(&:active?)
    proposals_by_message_id = proposals.select(&:ai_chat_message_id).group_by(&:ai_chat_message_id)
    unattached_proposals = proposals.select { |p| p.ai_chat_message_id.nil? }

    thread_html = render_to_string(
      partial: "ai_chat_sessions/chat_thread",
      formats: [ :html ],
      locals: {
        chat_session: chat_session,
        messages: messages,
        proposals_by_message_id: proposals_by_message_id,
        unattached_proposals: unattached_proposals
      }
    )
    rules_strip_html = render_to_string(
      partial: "ai_chat_sessions/rules_strip",
      formats: [ :html ],
      locals: {
        chat_session: chat_session,
        active_rules: chat_session.active_conversation_rules
      }
    )
    pending_bar_html = render_to_string(
      partial: "ai_chat_sessions/pending_jump_bar",
      formats: [ :html ],
      locals: { active_proposal: active_proposal }
    )

    {
      ok: true,
      thread_html: thread_html,
      rules_strip_html: rules_strip_html,
      pending_bar_html: pending_bar_html,
      has_active_proposal: active_proposal.present?,
      active_proposal_id: active_proposal&.id,
      composer_placeholder: active_proposal.present? ? t("ai_chat_sessions.refinement_placeholder") : t("ai_chat_sessions.message_placeholder")
    }
  end

  # Renders a menu message error in JSON or redirects back to menu chat for HTML.
  #
  # @param message [String]
  # @param status [Symbol]
  # @return [void]
  def render_menu_error(message, status:)
    respond_to do |format|
      format.html { redirect_to ai_chat_path, alert: message }
      format.json { render json: { ok: false, error: message }, status: status }
    end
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
      format.html { redirect_to ai_chat_path(mode: "pantry") }
      format.json { render json: { ok: true, redirect_url: ai_chat_path(mode: "pantry") }, status: :ok }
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
      format.html { redirect_to ai_chat_path(mode: "pantry"), alert: message }
      format.json { render json: { ok: false, error: message }, status: status }
    end
  end
end
