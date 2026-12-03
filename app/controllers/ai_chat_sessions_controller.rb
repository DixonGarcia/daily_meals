# Manages persisted Gemini AI Copilot chat sessions, phase transitions, shortlist edits,
# and atomic application of proposed weekly menus.
class AiChatSessionsController < ApplicationController
  before_action :set_chat_session, only: %i[switch apply destroy generate_menu back_to_discussion remove_shortlist_item]

  rate_limit to: 15, within: 5.minutes, only: :generate_menu, with: -> {
    redirect_to ai_chat_path, alert: t("ai_chat_messages.controller.rate_limited")
  }

  # GET /ai_chat
  # Renders the dedicated 3-phase conversational Gemini AI planner workspace.
  # Optionally pre-targets a specific ISO week when ?week= is provided during Phase 1 discussion.
  #
  # @return [void]
  def show
    @active_chat_session = resolve_active_chat_session
    pretarget_week_from_params(@active_chat_session)

    @household_setting = HouseholdSetting.current_or_default
    @current_week = PlanningWeek.current
    @upcoming_week = PlanningWeek.upcoming
    @copilot_target_week = @active_chat_session.target_week
    @chat_sessions = AiChatSession.left_joins(:ai_chat_messages)
                                  .select("ai_chat_sessions.*, COUNT(ai_chat_messages.id) AS messages_count")
                                  .group("ai_chat_sessions.id")
                                  .order(updated_at: :desc)
                                  .limit(30)
                                  .load
    if @active_chat_session.proposed_plan.present?
      @dishes = Dish.order(:name)
      @dishes_by_id = @dishes.index_by(&:id)
      @copilot_target_plans_by_date = MealPlan.includes(:lunch_dish, :dinner_dish).in_week(@copilot_target_week).index_by(&:date)
    else
      @dishes = []
      @dishes_by_id = {}
      @copilot_target_plans_by_date = {}
    end
  end

  # POST /ai_chat_sessions
  # Creates a new persisted chat session and sets it as active.
  #
  # @return [void]
  def create
    title = "#{t('ai_chat_sessions.default_title')} (#{Time.current.strftime('%d/%m %H:%M')})"
    chat_session = AiChatSession.create!(
      title: title,
      parameters: AiChatSession::DEFAULT_PARAMETERS,
      week_start_date: PlanningWeek.default_for_planning.start_date
    )
    session[:active_ai_chat_session_id] = chat_session.id
    redirect_to ai_chat_path, notice: t("ai_chat_sessions.controller.created")
  end

  # PATCH /ai_chat_sessions/:id/switch
  # Switches the currently active chat session in the AI chat workspace.
  #
  # @return [void]
  def switch
    session[:active_ai_chat_session_id] = @chat_session.id
    redirect_to ai_chat_path, notice: t("ai_chat_sessions.controller.switched")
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

  # POST /ai_chat_sessions/:id/apply
  # Atomically loads the session's proposed menu (with optional editable overrides) and/or proposed new dishes.
  #
  # @return [void]
  def apply
    safe_plan_overrides = permitted_plan_overrides
    safe_dish_overrides = permitted_dish_overrides
    was_proposed = @chat_session.proposed? && (@chat_session.proposed_plan.present? || safe_plan_overrides.present?)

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

  # DELETE /ai_chat_sessions/:id
  # Removes a persisted chat session and its messages.
  #
  # @return [void]
  def destroy
    @chat_session.destroy!
    session.delete(:active_ai_chat_session_id) if session[:active_ai_chat_session_id].to_i == @chat_session.id
    redirect_to ai_chat_path, notice: t("ai_chat_sessions.controller.deleted")
  end

  private

  # Finds the single active AiChatSession or creates a default initial session.
  #
  # @return [AiChatSession]
  def resolve_active_chat_session
    if session[:active_ai_chat_session_id].present?
      found = AiChatSession.includes(:ai_chat_messages).find_by(id: session[:active_ai_chat_session_id])
      return found if found
    end

    latest = AiChatSession.includes(:ai_chat_messages).order(updated_at: :desc).first
    return latest if latest

    created = AiChatSession.create!(
      title: "#{t('ai_chat_sessions.default_title')} (#{Time.current.strftime('%d/%m')})",
      parameters: AiChatSession::DEFAULT_PARAMETERS,
      week_start_date: PlanningWeek.default_for_planning.start_date
    )
    session[:active_ai_chat_session_id] = created.id
    created
  end

  # Updates the active session's target week when a valid ?week= param is passed during Phase 1 discussion
  # without an active proposed plan.
  #
  # @param chat_session [AiChatSession]
  # @return [void]
  def pretarget_week_from_params(chat_session)
    return if params[:week].blank?
    return unless chat_session.discussing? && chat_session.proposed_plan.blank?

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
