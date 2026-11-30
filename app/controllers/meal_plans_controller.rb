# Handles dashboard and calendar actions for dated MealPlan planning.
class MealPlansController < ApplicationController
  allow_guest_access only: :index

  # GET /
  # GET /meal_plans
  # Renders the dashboard featuring the dated daily/weekly calendar, shopping summary,
  # and (when authenticated) Gemini AI Copilot chat.
  #
  # @return [void]
  def index
    @view_mode = params[:view] == "week" ? "week" : "day"
    @today = Date.current
    @current_week = PlanningWeek.current
    @upcoming_week = PlanningWeek.upcoming

    resolve_calendar_context

    @meal_plans_by_date = MealPlan.for_week(@week)
    if @view_mode == "day"
      @tomorrow_date = @selected_date + 1
      @tomorrow_visible = authenticated? || PlanningWeek.new(@tomorrow_date).guest_accessible?
      if @tomorrow_visible
        @tomorrow_plan = @meal_plans_by_date[@tomorrow_date] ||
                         MealPlan.with_dishes_and_ingredients.find_by(date: @tomorrow_date) ||
                         MealPlan.new(date: @tomorrow_date)
        @tomorrow_defrost_items = @tomorrow_plan.defrost_ingredient_names
      end
    end
    @week_empty = @meal_plans_by_date.values.all? { |p| p.lunch_dish_id.blank? && p.dinner_dish_id.blank? }

    @household_setting = HouseholdSetting.current_or_default
    @servings = current_household_servings(@household_setting)
    week_plans = @meal_plans_by_date.values.select(&:persisted?)
    @shopping_summary = ShoppingListGenerator.new(servings: @servings, meal_plans: week_plans).generate_grouped

    return unless authenticated?

    @has_previous_week_meals = @view_mode == "week" && @week_empty &&
                               MealPlan.in_week(@week.previous)
                                       .where("lunch_dish_id IS NOT NULL OR dinner_dish_id IS NOT NULL")
                                       .exists?
    @dishes = Dish.order(:name)
    @dishes_by_id = @dishes.index_by(&:id)
    @active_chat_session = resolve_active_chat_session
    @copilot_target_week = @active_chat_session.target_week
    @copilot_target_plans_by_date = if @active_chat_session.proposed_plan.blank?
      {}
    elsif @copilot_target_week == @week
      @meal_plans_by_date
    else
      MealPlan.includes(:lunch_dish, :dinner_dish).in_week(@copilot_target_week).index_by(&:date)
    end
  end

  # PATCH /meal_plans/update_day
  # Updates the lunch and dinner dish choices for a specific calendar date.
  #
  # @return [void]
  def update_day
    target_date = PlanningWeek.parse_date(params.expect(:date))
    unless target_date
      return redirect_to root_path, alert: t("meal_plans.controller.invalid_date")
    end

    plan = MealPlan.find_or_initialize_by(date: target_date)
    plan.lunch_dish_id = params[:lunch_dish_id].presence
    plan.dinner_dish_id = params[:dinner_dish_id].presence
    plan.lunch_cooked = true if plan.will_save_change_to_lunch_dish_id? || plan.lunch_dish_id.blank?
    plan.dinner_cooked = true if plan.will_save_change_to_dinner_dish_id? || plan.dinner_dish_id.blank?

    day_translated = t("days_of_week.#{target_date.strftime('%A').downcase}", default: target_date.strftime("%A"))
    redirect_params = { view: params[:view].presence, date: target_date.iso8601 }.compact

    if plan.save
      redirect_to root_path(redirect_params), notice: t("meal_plans.controller.updated", day: "#{day_translated} #{target_date.day}")
    else
      redirect_to root_path(redirect_params), alert: t("meal_plans.controller.error_update", day: day_translated, errors: plan.errors.full_messages.join(", "))
    end
  rescue ActiveRecord::InvalidForeignKey
    redirect_to root_path(redirect_params), alert: t("meal_plans.controller.invalid_dish")
  end

  # PATCH /meal_plans/update_week
  # Atomically updates lunch and dinner dish selections across all submitted dates of the target week.
  #
  # @return [void]
  def update_week
    week = PlanningWeek.parse_strict(params.expect(:week))
    return head :unprocessable_content unless week

    raw_days = params[:days]
    unless raw_days.is_a?(ActionController::Parameters) || raw_days.is_a?(Hash)
      return redirect_to root_path(view: "week", week: week.key), alert: t("meal_plans.controller.invalid_week_dates")
    end

    valid_date_keys = week.dates.map(&:iso8601)
    submitted_keys = raw_days.keys.map(&:to_s)
    if submitted_keys.empty?
      return redirect_to root_path(view: "week", week: week.key), alert: t("meal_plans.controller.invalid_week_dates")
    end
    unless submitted_keys.all? { |key| valid_date_keys.include?(key) }
      return head :unprocessable_content
    end

    days_schema = submitted_keys.each_with_object({}) do |date_key, hash|
      hash[date_key.to_sym] = [ :lunch_dish_id, :dinner_dish_id, :lunch_cooked, :dinner_cooked ]
    end
    days_params = params.expect(days: [ days_schema ])

    entries = submitted_keys.map do |date_key|
      day_attrs = days_params[date_key]
      entry = {
        date: date_key,
        lunch_dish_id: day_attrs[:lunch_dish_id].presence,
        dinner_dish_id: day_attrs[:dinner_dish_id].presence
      }
      entry[:lunch_cooked] = day_attrs[:lunch_cooked] if day_attrs.key?(:lunch_cooked)
      entry[:dinner_cooked] = day_attrs[:dinner_cooked] if day_attrs.key?(:dinner_cooked)
      entry
    end

    if MealPlan.save_week!(week, entries)
      redirect_to root_path(view: "week", week: week.key), notice: t("meal_plans.controller.week_updated")
    else
      redirect_to root_path(view: "week", week: week.key), alert: t("meal_plans.controller.invalid_week_dates")
    end
  end

  # PATCH /meal_plans/toggle_slot_cooked
  # Toggles whether an assigned lunch or dinner slot was cooked or skipped.
  #
  # @return [void]
  def toggle_slot_cooked
    target_date = PlanningWeek.parse_date(params.expect(:date))
    slot = params[:slot].to_s
    view_param = params[:view] == "week" ? "week" : "day"
    redirect_params = {
      view: view_param,
      date: (target_date&.iso8601 unless view_param == "week"),
      week: (PlanningWeek.parse_strict(params[:week])&.key if view_param == "week")
    }.compact

    unless target_date
      return redirect_to root_path(redirect_params), alert: t("meal_plans.controller.invalid_date")
    end

    unless %w[lunch dinner].include?(slot)
      return redirect_to root_path(redirect_params), alert: t("meal_plans.controller.invalid_slot")
    end

    plan = MealPlan.find_by(date: target_date)
    dish_id_attr = :"#{slot}_dish_id"
    cooked_attr = :"#{slot}_cooked"

    if plan.nil? || plan.public_send(dish_id_attr).blank?
      return redirect_to root_path(redirect_params), alert: t("meal_plans.controller.slot_empty")
    end

    new_cooked = !plan.public_send(:"#{cooked_attr}?")
    plan.update!(cooked_attr => new_cooked)

    notice_key = new_cooked ? "meal_plans.controller.slot_marked_cooked" : "meal_plans.controller.slot_marked_not_cooked"
    redirect_to root_path(redirect_params), notice: t(notice_key)
  end

  # POST /meal_plans/copy_previous_week
  # Copies meal assignments from the preceding ISO week into empty slots of the requested week.
  #
  # @return [void]
  def copy_previous_week
    week = PlanningWeek.parse_strict(params.expect(:week))
    unless week
      return redirect_to root_path(view: "week"), alert: t("meal_plans.controller.invalid_week")
    end

    copied_count = MealPlan.copy_week!(from: week.previous, to: week, overwrite: false)

    if copied_count.positive?
      redirect_to root_path(view: "week", week: week.key), notice: t("meal_plans.controller.copied_previous_week", count: copied_count)
    else
      redirect_to root_path(view: "week", week: week.key), alert: t("meal_plans.controller.nothing_to_copy")
    end
  end

  private

  # Resolves @week and @selected_date from query parameters, clamping guest requests
  # strictly to current and upcoming weeks.
  #
  # @return [void]
  def resolve_calendar_context
    if @view_mode == "day"
      requested_date = PlanningWeek.parse_date(params[:date])
      if requested_date
        @selected_date = requested_date
        @week = PlanningWeek.new(@selected_date)
      elsif params[:week].present?
        @week = PlanningWeek.parse(params[:week])
        @selected_date = @week.include?(@today) ? @today : @week.start_date
      else
        @selected_date = @today
        @week = @current_week
      end
    else
      @week = params[:week].present? ? PlanningWeek.parse(params[:week]) : @current_week
      @selected_date = @week.include?(@today) ? @today : @week.start_date
    end

    return if authenticated? || @week.guest_accessible?

    @week = @current_week
    @selected_date = @today
  end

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
end
