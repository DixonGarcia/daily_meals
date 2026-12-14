# Manages persisted Gemini AI Copilot chat sessions across two strictly isolated modes:
# "menu" (3-phase weekly meal planning) and "pantry" (voice/text inventory updates + 1-tap inventory).
class AiChatSessionsController < ApplicationController
  before_action :set_chat_session, only: %i[switch apply destroy generate_menu back_to_discussion remove_shortlist_item remove_rule accept_profile_suggestion dismiss_profile_suggestion apply_pantry discard_pantry undo_pantry]
  before_action :require_menu_mode!, only: %i[generate_menu back_to_discussion remove_shortlist_item remove_rule accept_profile_suggestion dismiss_profile_suggestion apply]
  before_action :require_pantry_mode!, only: %i[apply_pantry discard_pantry undo_pantry]

  rate_limit to: 15, within: 5.minutes, only: :generate_menu, with: -> {
    redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.rate_limited")
  }

  # GET /ai_chat
  # Renders either the 3-phase weekly meal planner (?mode=menu, default)
  # or the Pantry & Fridge inventory workspace (?mode=pantry, ?tab=chat|inventory).
  #
  # @return [void]
  def show
    @mode = params[:mode] == "pantry" ? "pantry" : "menu"
    @pantry_tab = params[:tab] == "inventory" ? "inventory" : "chat"

    if @mode == "pantry"
      load_pantry_workspace
    else
      load_menu_workspace
    end
  end

  # POST /ai_chat_sessions
  # Creates a new persisted chat session in the requested mode ("menu" or "pantry") and sets it as active.
  #
  # @return [void]
  def create
    target_mode = params[:mode] == "pantry" ? "pantry" : "menu"

    if target_mode == "pantry"
      chat_session = AiChatSession.create!(
        title: "#{t('ai_chat_sessions.pantry.default_title')} (#{Time.current.strftime('%d/%m %H:%M')})",
        mode: "pantry"
      )
      session[:active_pantry_chat_session_id] = chat_session.id
      redirect_to ai_chat_path(mode: "pantry"), notice: t("ai_chat_sessions.controller.pantry_created")
    else
      title = "#{t('ai_chat_sessions.default_title')} (#{Time.current.strftime('%d/%m %H:%M')})"
      chat_session = AiChatSession.create!(
        title: title,
        mode: "menu",
        parameters: AiChatSession::DEFAULT_PARAMETERS,
        week_start_date: PlanningWeek.default_for_planning.start_date
      )
      session[:active_ai_chat_session_id] = chat_session.id
      redirect_to ai_chat_path, notice: t("ai_chat_sessions.controller.created")
    end
  end

  # PATCH /ai_chat_sessions/:id/switch
  # Switches the currently active menu chat session in the AI chat workspace.
  #
  # @return [void]
  def switch
    if @chat_session.pantry_mode?
      session[:active_pantry_chat_session_id] = @chat_session.id
      redirect_to ai_chat_path(mode: "pantry"), notice: t("ai_chat_sessions.controller.switched")
    else
      session[:active_ai_chat_session_id] = @chat_session.id
      redirect_to ai_chat_path, notice: t("ai_chat_sessions.controller.switched")
    end
  end

  # POST /ai_chat_sessions/:id/generate_menu
  # Triggers Phase 2 menu generation from the session's conversation history and shortlist.
  #
  # @return [void]
  def generate_menu
    session[:active_ai_chat_session_id] = @chat_session.id
    AiCopilotService.new.generate_menu!(session: @chat_session)
    redirect_to ai_chat_path, notice: t("ai_chat_sessions.controller.menu_generated")
  rescue GeminiClient::ConfigurationError
    redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.missing_api_key")
  rescue GeminiClient::ApiError
    redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.api_error")
  end

  # PATCH /ai_chat_sessions/:id/back_to_discussion
  # Returns the session from Phase 3 ("proposed") back to Phase 1 ("discussing") while preserving shortlist.
  #
  # @return [void]
  def back_to_discussion
    session[:active_ai_chat_session_id] = @chat_session.id
    AiCopilotService.new.back_to_discussion!(@chat_session)
    redirect_to ai_chat_path
  end

  # DELETE /ai_chat_sessions/:id/remove_shortlist_item
  # Removes a single dish from the session's "Platos en la mira" shortlist.
  #
  # @return [void]
  def remove_shortlist_item
    session[:active_ai_chat_session_id] = @chat_session.id
    AiCopilotService.new.remove_shortlist_item!(@chat_session, name: params.expect(:name))
    redirect_to ai_chat_path
  end

  # DELETE /ai_chat_sessions/:id/remove_rule
  # Removes a single persisted conversation rule (day exception or week constraint) from the session.
  #
  # @return [void]
  def remove_rule
    session[:active_ai_chat_session_id] = @chat_session.id
    rule_id = params.expect(:rule_id).to_s
    removed = ConversationRuleManager.new.remove_rule!(session: @chat_session, rule_id: rule_id)
    if removed
      @chat_session.reload
      respond_to do |format|
        format.html { redirect_to ai_chat_path, notice: t("ai_chat_sessions.rules.removed_notice") }
        format.json do
          rules_strip_html = render_to_string(
            partial: "ai_chat_sessions/rules_strip",
            formats: [ :html ],
            locals: { chat_session: @chat_session, active_rules: @chat_session.active_conversation_rules }
          )
          render json: {
            ok: true,
            rule_id: rule_id,
            rules_count: @chat_session.active_conversation_rules.size,
            rules_strip_html: rules_strip_html,
            notice: t("ai_chat_sessions.rules.removed_notice")
          }, status: :ok
        end
      end
    else
      respond_to do |format|
        format.html { redirect_to ai_chat_path, alert: t("ai_chat_sessions.rules.not_found_alert") }
        format.json { render json: { ok: false, error: t("ai_chat_sessions.rules.not_found_alert") }, status: :not_found }
      end
    end
  end

  # POST /ai_chat_sessions/:id/accept_profile_suggestion
  # Saves a detected lasting preference into HouseholdSetting#diet_guidelines and, for allergies,
  # removes conflicting dishes from the active proposal.
  #
  # @return [void]
  def accept_profile_suggestion
    session[:active_ai_chat_session_id] = @chat_session.id
    message_id = params.expect(:message_id)
    suggestion_id = params.expect(:suggestion_id).to_s

    result = ProfileSuggestionManager.new.accept!(
      session: @chat_session,
      message_id: message_id,
      suggestion_id: suggestion_id
    )

    case result[:status]
    when :accepted
      notice = if result[:purged_count].to_i.positive?
                 t("ai_chat_sessions.profile_suggestions.accepted_allergy_purged_notice",
                   line: result[:suggestion]["formatted_line"],
                   count: result[:purged_count])
      else
                 t("ai_chat_sessions.profile_suggestions.accepted_notice",
                   line: result[:suggestion]["formatted_line"])
      end
      render_profile_suggestion_response(result[:message], status: "accepted", suggestion_id: suggestion_id, notice: notice, purged_count: result[:purged_count])
    when :already_resolved
      respond_to do |format|
        format.html { redirect_to ai_chat_path, alert: t("ai_chat_sessions.profile_suggestions.already_resolved_alert") }
        format.json { render json: { ok: false, error: t("ai_chat_sessions.profile_suggestions.already_resolved_alert") }, status: :conflict }
      end
    else
      respond_to do |format|
        format.html { redirect_to ai_chat_path, alert: t("ai_chat_sessions.profile_suggestions.not_found_alert") }
        format.json { render json: { ok: false, error: t("ai_chat_sessions.profile_suggestions.not_found_alert") }, status: :not_found }
      end
    end
  end

  # POST /ai_chat_sessions/:id/dismiss_profile_suggestion
  # Marks a detected preference as "Solo esta vez" without saving it to the diet profile.
  #
  # @return [void]
  def dismiss_profile_suggestion
    session[:active_ai_chat_session_id] = @chat_session.id
    message_id = params.expect(:message_id)
    suggestion_id = params.expect(:suggestion_id).to_s

    result = ProfileSuggestionManager.new.dismiss!(
      session: @chat_session,
      message_id: message_id,
      suggestion_id: suggestion_id
    )

    case result[:status]
    when :dismissed
      notice = t("ai_chat_sessions.profile_suggestions.dismissed_notice")
      render_profile_suggestion_response(result[:message], status: "dismissed", suggestion_id: suggestion_id, notice: notice, purged_count: 0)
    when :already_resolved
      respond_to do |format|
        format.html { redirect_to ai_chat_path, alert: t("ai_chat_sessions.profile_suggestions.already_resolved_alert") }
        format.json { render json: { ok: false, error: t("ai_chat_sessions.profile_suggestions.already_resolved_alert") }, status: :conflict }
      end
    else
      respond_to do |format|
        format.html { redirect_to ai_chat_path, alert: t("ai_chat_sessions.profile_suggestions.not_found_alert") }
        format.json { render json: { ok: false, error: t("ai_chat_sessions.profile_suggestions.not_found_alert") }, status: :not_found }
      end
    end
  end

  # POST /ai_chat_sessions/:id/apply
  # Atomically loads the session's proposed menu (with optional editable overrides) and/or proposed new dishes.
  #
  # @return [void]
  def apply
    safe_plan_overrides = permitted_plan_overrides
    safe_dish_overrides = permitted_dish_overrides
    was_proposed = @chat_session.proposed_changes.present? || (
      @chat_session.proposed? && (
        @chat_session.proposed_plan.present? ||
        safe_plan_overrides.present?
      )
    )

    if AiCopilotService.new.apply_session_plan!(
      @chat_session,
      dish_overrides: safe_dish_overrides,
      plan_overrides: safe_plan_overrides
    )
      if was_proposed
        redirect_to root_path(view: "week", week: @chat_session.target_week.key), notice: t("ai_chat_sessions.controller.applied")
      else
        redirect_to ai_chat_path, notice: t("ai_chat_sessions.controller.dishes_saved")
      end
    else
      redirect_to ai_chat_path, alert: t("ai_chat_sessions.controller.apply_error")
    end
  end

  # POST /ai_chat_sessions/:id/apply_pantry
  # Atomically applies selected pending pantry inventory proposals from a pantry session.
  #
  # @return [void]
  def apply_pantry
    return_tab = params[:return_tab] == "inventory" ? "inventory" : "chat"
    selected_ids = Array(params[:change_ids]).map(&:to_s).reject(&:blank?)

    if selected_ids.empty?
      redirect_to ai_chat_path(mode: "pantry", tab: return_tab), alert: t("ai_chat_sessions.pantry.none_selected_alert")
      return
    end

    applied_count = PantryCopilotService.new.apply_pending_changes!(
      session: @chat_session,
      selected_change_ids: selected_ids
    )

    if applied_count.zero?
      redirect_to ai_chat_path(mode: "pantry", tab: return_tab),
                  alert: t("ai_chat_sessions.pantry.none_selected_alert")
    else
      redirect_to ai_chat_path(mode: "pantry", tab: return_tab),
                  notice: t("ai_chat_sessions.pantry.applied_notice", count: applied_count)
    end
  end

  # DELETE /ai_chat_sessions/:id/discard_pantry
  # Discards all unconfirmed pending pantry changes on the pantry session.
  #
  # @return [void]
  def discard_pantry
    PantryCopilotService.new.discard_pending_changes!(session: @chat_session)
    redirect_to ai_chat_path(mode: "pantry"), notice: t("ai_chat_sessions.pantry.discarded_notice")
  end

  # POST /ai_chat_sessions/:id/undo_pantry
  # Atomically reverts an auto-applied pantry batch on a specific assistant message using its prior snapshot.
  #
  # @return [void]
  def undo_pantry
    session[:active_pantry_chat_session_id] = @chat_session.id
    result = PantryCopilotService.new.undo_applied_batch!(
      session: @chat_session,
      message_id: params.expect(:message_id)
    )

    case result[:status]
    when :undone
      redirect_to ai_chat_path(mode: "pantry"),
                  notice: t("ai_chat_sessions.pantry.undo_notice", count: result[:restored_count])
    when :partial
      redirect_to ai_chat_path(mode: "pantry"),
                  notice: t(
                    "ai_chat_sessions.pantry.undo_partial_notice",
                    count: result[:restored_count],
                    skipped: result[:skipped_names].join(", ")
                  )
    when :conflict
      redirect_to ai_chat_path(mode: "pantry"),
                  alert: t("ai_chat_sessions.pantry.undo_conflict_alert", skipped: result[:skipped_names].join(", "))
    when :already_undone
      redirect_to ai_chat_path(mode: "pantry"), alert: t("ai_chat_sessions.pantry.undo_already_undone_alert")
    else
      redirect_to ai_chat_path(mode: "pantry"), alert: t("ai_chat_sessions.pantry.undo_not_found_alert")
    end
  end

  # DELETE /ai_chat_sessions/:id
  # Removes a persisted chat session and its messages.
  #
  # @return [void]
  def destroy
    was_pantry = @chat_session.pantry_mode?
    @chat_session.destroy!
    session.delete(:active_ai_chat_session_id) if session[:active_ai_chat_session_id].to_i == @chat_session.id
    session.delete(:active_pantry_chat_session_id) if session[:active_pantry_chat_session_id].to_i == @chat_session.id
    redirect_to(was_pantry ? ai_chat_path(mode: "pantry") : ai_chat_path, notice: t("ai_chat_sessions.controller.deleted"))
  end

  private

  # Renders HTML redirect or JSON fragment response after accepting/dismissing a profile suggestion.
  #
  # @param message [AiChatMessage]
  # @param status [String]
  # @param suggestion_id [String]
  # @param notice [String]
  # @param purged_count [Integer]
  # @return [void]
  def render_profile_suggestion_response(message, status:, suggestion_id:, notice:, purged_count:)
    respond_to do |format|
      format.html { redirect_to ai_chat_path, notice: notice }
      format.json do
        card_html = render_to_string(
          partial: "ai_chat_sessions/profile_suggestions_card",
          formats: [ :html ],
          locals: { message: message, chat_session: @chat_session }
        )
        render json: {
          ok: true,
          status: status,
          suggestion_id: suggestion_id,
          purged_count: purged_count,
          card_html: card_html,
          notice: notice
        }, status: :ok
      end
    end
  end

  # Loads state for the weekly menu planning workspace (?mode=menu).
  #
  # @return [void]
  def load_menu_workspace
    @active_chat_session = resolve_active_menu_session
    pretarget_week_from_params(@active_chat_session)

    @household_setting = HouseholdSetting.current_or_default
    @copilot_target_week = @active_chat_session.target_week
    @chat_sessions = AiChatSession.menu_mode
                                  .left_joins(:ai_chat_messages)
                                  .select("ai_chat_sessions.*, COUNT(ai_chat_messages.id) AS messages_count")
                                  .group("ai_chat_sessions.id")
                                  .order(updated_at: :desc)
                                  .limit(30)
                                  .load
    @proposals = @active_chat_session.ai_chat_proposals.to_a
    @active_proposal = @proposals.find(&:active?)
    @proposals_by_message_id = @proposals.select(&:ai_chat_message_id).group_by(&:ai_chat_message_id)
    @unattached_proposals = @proposals.select { |p| p.ai_chat_message_id.nil? }
  end

  # Loads state for the pantry & fridge inventory workspace (?mode=pantry).
  #
  # @return [void]
  def load_pantry_workspace
    @active_chat_session = resolve_active_pantry_session
    @household_setting = HouseholdSetting.current_or_default
    @chat_sessions = []

    pantry_items = Ingredient.in_pantry.order(:name).to_a
    @ad_hoc_pantry_items = PantryItem.in_pantry.ordered_for_pantry.to_a
    grouped = pantry_items.group_by(&:supermarket_section)
    ordered_keys = grouped.keys.sort_by { |section| Ingredient::SECTIONS.index(section) || Ingredient::SECTIONS.length }
    @pantry_sections = ordered_keys.each_with_object({}) { |sec, hash| hash[sec] = grouped[sec] }
    @pantry_items_count = pantry_items.size + @ad_hoc_pantry_items.size
    @stale_perishables_count = pantry_items.count(&:stale_perishable?) + @ad_hoc_pantry_items.count(&:stale_perishable?)
  end

  # Finds the single active menu-mode AiChatSession or creates a default initial session.
  #
  # @return [AiChatSession]
  def resolve_active_menu_session
    if session[:active_ai_chat_session_id].present?
      found = AiChatSession.menu_mode.includes(:ai_chat_messages, :ai_chat_proposals).find_by(id: session[:active_ai_chat_session_id])
      return found if found
    end

    latest = AiChatSession.menu_mode.includes(:ai_chat_messages, :ai_chat_proposals).order(updated_at: :desc).first
    return latest if latest

    created = AiChatSession.create!(
      title: "#{t('ai_chat_sessions.default_title')} (#{Time.current.strftime('%d/%m')})",
      mode: "menu",
      parameters: AiChatSession::DEFAULT_PARAMETERS,
      week_start_date: PlanningWeek.default_for_planning.start_date
    )
    session[:active_ai_chat_session_id] = created.id
    created
  end

  # Finds the dedicated active pantry-mode AiChatSession or creates one.
  #
  # @return [AiChatSession]
  def resolve_active_pantry_session
    if session[:active_pantry_chat_session_id].present?
      found = AiChatSession.pantry_mode.includes(:ai_chat_messages).find_by(id: session[:active_pantry_chat_session_id])
      return found if found
    end

    latest = AiChatSession.pantry_mode.includes(:ai_chat_messages).order(updated_at: :desc).first
    if latest
      session[:active_pantry_chat_session_id] = latest.id
      return latest
    end

    created = AiChatSession.create!(
      title: t("ai_chat_sessions.pantry.default_title"),
      mode: "pantry"
    )
    session[:active_pantry_chat_session_id] = created.id
    created
  end

  # Updates the active session's target week when a valid ?week= param is passed during Phase 1 discussion
  # without an active proposed plan.
  #
  # @param chat_session [AiChatSession]
  # @return [void]
  def pretarget_week_from_params(chat_session)
    return if params[:week].blank?
    return unless chat_session.discussing? &&
                  chat_session.proposed_plan.blank? &&
                  chat_session.proposed_changes.blank? &&
                  chat_session.ai_chat_proposals.none?(&:active?)

    requested_week = PlanningWeek.parse_strict(params[:week])
    return unless requested_week && [ PlanningWeek.current, PlanningWeek.upcoming ].include?(requested_week)
    return unless chat_session.week_start_date != requested_week.start_date

    chat_session.update!(week_start_date: requested_week.start_date)
  end

  # Finds the target AiChatSession by ID.
  #
  # @return [void]
  def set_chat_session
    @chat_session = AiChatSession.find(params.expect(:id))
  end

  # Ensures menu-only actions cannot target a pantry-mode session.
  #
  # @return [void]
  def require_menu_mode!
    return if @chat_session.menu_mode?

    respond_to do |format|
      format.html { redirect_to ai_chat_path, alert: t("ai_chat_sessions.controller.invalid_mode") }
      format.json { render json: { ok: false, error: t("ai_chat_sessions.controller.invalid_mode") }, status: :unprocessable_content }
    end
  end

  # Ensures pantry-only actions cannot target a menu-mode session.
  #
  # @return [void]
  def require_pantry_mode!
    return if @chat_session.pantry_mode?

    redirect_to ai_chat_path(mode: "pantry"), alert: t("ai_chat_sessions.controller.invalid_mode")
  end

  # Safely extracts permitted plan_overrides keyed by canonical weekday names.
  #
  # @return [Hash, nil]
  def permitted_plan_overrides
    raw = params[:plan_overrides]
    return nil unless raw.is_a?(ActionController::Parameters)

    MealPlan::DAYS_OF_WEEK.each_with_object({}) do |day, result|
      day_params = raw[day]
      next unless day_params.is_a?(ActionController::Parameters)

      result[day] = day_params.permit(:lunch_dish_id, :dinner_dish_id).to_h
    end.presence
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
