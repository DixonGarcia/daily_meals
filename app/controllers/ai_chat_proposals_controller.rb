# Handles owner actions on a living AiChatProposal inside a menu-mode AiChatSession:
# selectively applying checked slots, removing proposed new dishes (with cascading slot removal),
# and discarding an active proposal into a one-line history entry.
class AiChatProposalsController < ApplicationController
  before_action :set_chat_session
  before_action :require_menu_mode!
  before_action :set_proposal

  # POST /ai_chat_sessions/:ai_chat_session_id/proposals/:id/apply
  # Applies only the checked slot changes (and included new dishes) while keeping the chat open.
  #
  # @return [void]
  def apply
    session[:active_ai_chat_session_id] = @chat_session.id

    unless @proposal.active?
      redirect_to ai_chat_path, alert: t("ai_chat_sessions.proposals.not_active_alert")
      return
    end

    selected_ids = Array(params.permit(change_ids: [])[:change_ids]).map(&:to_s).reject(&:blank?)
    safe_dish_overrides = permitted_dish_overrides

    if selected_ids.empty? && @proposal.changes?
      redirect_to ai_chat_path, alert: t("ai_chat_sessions.proposals.none_selected_alert")
      return
    end

    result = AiProposalService.new.apply!(
      proposal: @proposal,
      selected_change_ids: @proposal.changes? ? selected_ids : nil,
      dish_overrides: safe_dish_overrides
    )

    if result[:applied]
      redirect_to ai_chat_path, notice: t("ai_chat_sessions.proposals.applied_notice")
    elsif result[:reason] == :allergen_violation
      redirect_to ai_chat_path, alert: t(
        "ai_chat_sessions.profile_suggestions.allergen_apply_blocked_alert",
        allergens: Array(result[:blocked_allergens]).join(", ")
      )
    elsif result[:reason] == :error
      redirect_to ai_chat_path, alert: t("ai_chat_sessions.controller.apply_error")
    elsif result[:reason] == :not_active
      redirect_to ai_chat_path, alert: t("ai_chat_sessions.proposals.not_active_alert")
    else
      redirect_to ai_chat_path, alert: t("ai_chat_sessions.proposals.none_selected_alert")
    end
  end

  # PATCH /ai_chat_sessions/:ai_chat_session_id/proposals/:id/toggle_change
  # Persists the checked/unchecked state of a single slot change in the active proposal.
  #
  # @return [void]
  def toggle_change
    session[:active_ai_chat_session_id] = @chat_session.id

    unless @proposal.active?
      render_proposal_error(t("ai_chat_sessions.proposals.not_active_alert"), status: :conflict)
      return
    end

    change_id = params.expect(:change_id).to_s
    permitted_toggle = params.permit(:selected)
    if !permitted_toggle.key?(:selected) || permitted_toggle[:selected].nil? || permitted_toggle[:selected] == ""
      render_proposal_error(t("ai_chat_sessions.async.action_error"), status: :unprocessable_content)
      return
    end

    result = AiProposalService.new.toggle_change!(
      proposal: @proposal,
      change_id: change_id,
      selected: permitted_toggle[:selected]
    )

    unless result[:found]
      if result[:reason] == :not_active
        render_proposal_error(t("ai_chat_sessions.proposals.not_active_alert"), status: :conflict)
      else
        render_proposal_error(t("ai_chat_sessions.proposals.change_not_found_alert"), status: :not_found)
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to ai_chat_path }
      format.json do
        render json: {
          ok: true,
          change_id: change_id,
          selected: result[:selected],
          selected_count: result[:selected_count],
          total_count: result[:total_count]
        }, status: :ok
      end
    end
  end

  # DELETE /ai_chat_sessions/:ai_chat_session_id/proposals/:id/remove_new_dish
  # Removes a proposed new dish from the active proposal and cascades removal to referencing slots.
  #
  # @return [void]
  def remove_new_dish
    session[:active_ai_chat_session_id] = @chat_session.id

    unless @proposal.active?
      render_proposal_error(t("ai_chat_sessions.proposals.not_active_alert"), status: :conflict)
      return
    end

    AiProposalService.new.remove_new_dish!(
      proposal: @proposal,
      dish_id_or_name: params.expect(:dish_id)
    )
    @proposal.reload

    respond_to do |format|
      format.html { redirect_to ai_chat_path, notice: t("ai_chat_sessions.proposals.new_dish_removed_notice") }
      format.json do
        card_html = if @proposal.active?
                      render_to_string(
                        partial: "ai_chat_sessions/living_proposal_card",
                        formats: [ :html ],
                        locals: { proposal: @proposal, chat_session: @chat_session }
                      )
        else
                      render_to_string(
                        partial: "ai_chat_sessions/proposal_history_pill",
                        formats: [ :html ],
                        locals: { proposal: @proposal }
                      )
        end
        pending_bar_html = render_to_string(
          partial: "ai_chat_sessions/pending_jump_bar",
          formats: [ :html ],
          locals: { active_proposal: @proposal.active? ? @proposal : nil }
        )

        render json: {
          ok: true,
          proposal_id: @proposal.id,
          proposal_status: @proposal.status,
          card_html: card_html,
          pending_bar_html: pending_bar_html,
          selected_count: @proposal.selected_changes_count,
          composer_placeholder: @proposal.active? ? t("ai_chat_sessions.refinement_placeholder") : t("ai_chat_sessions.message_placeholder"),
          notice: t("ai_chat_sessions.proposals.new_dish_removed_notice")
        }, status: :ok
      end
    end
  end

  # DELETE /ai_chat_sessions/:ai_chat_session_id/proposals/:id/discard
  # Discards an active proposal, leaving a one-line summary in chat history.
  #
  # @return [void]
  def discard
    session[:active_ai_chat_session_id] = @chat_session.id

    unless @proposal.active?
      redirect_to ai_chat_path, alert: t("ai_chat_sessions.proposals.not_active_alert")
      return
    end

    AiProposalService.new.discard!(proposal: @proposal)
    redirect_to ai_chat_path, notice: t("ai_chat_sessions.proposals.discarded_notice")
  end

  private

  # Finds the parent AiChatSession.
  #
  # @return [void]
  def set_chat_session
    @chat_session = AiChatSession.find(params.expect(:ai_chat_session_id))
  end

  # Ensures proposal actions cannot target a pantry-mode session.
  #
  # @return [void]
  def require_menu_mode!
    return if @chat_session.menu_mode?

    render_proposal_error(t("ai_chat_sessions.controller.invalid_mode"), status: :unprocessable_content)
  end

  # Renders a proposal error in JSON or redirects back to menu chat for HTML.
  #
  # @param message [String]
  # @param status [Symbol]
  # @return [void]
  def render_proposal_error(message, status:)
    respond_to do |format|
      format.html { redirect_to ai_chat_path, alert: message }
      format.json { render json: { ok: false, error: message }, status: status }
    end
  end

  # Finds the target AiChatProposal scoped to the parent chat session.
  #
  # @return [void]
  def set_proposal
    @proposal = @chat_session.ai_chat_proposals.find(params.expect(:id))
  end

  # Safely extracts permitted dish_overrides for proposed new dishes and their ingredients.
  #
  # @return [Hash, nil]
  def permitted_dish_overrides
    raw = params[:dish_overrides]
    return nil unless raw.is_a?(ActionController::Parameters)

    raw.keys.each_with_object({}) do |key, result|
      dish_params = raw[key]
      next unless dish_params.is_a?(ActionController::Parameters)

      permitted = dish_params.permit(:included, :name, :category, categories: []).to_h
      raw_ings = dish_params[:ingredients]
      if raw_ings.is_a?(ActionController::Parameters)
        permitted["ingredients"] = raw_ings.keys.each_with_object({}) do |i_key, ing_hash|
          i_params = raw_ings[i_key]
          next unless i_params.is_a?(ActionController::Parameters)

          ing_hash[i_key] = i_params.permit(:included, :name, :supermarket_section, :suggested_quantity).to_h
        end
      end
      result[key] = permitted
    end.presence
  end
end
