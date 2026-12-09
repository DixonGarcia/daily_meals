# Consolidates secondary configuration views (Household Diet Profile, Pantry Index, Dishes Catalog, Autonomous Agent, and API Integrations).
class SettingsController < ApplicationController
  # Allowed tab identifiers for /settings.
  VALID_TABS = %w[diet pantry dishes agent integrations].freeze

  # Allowed status filter values on the Settings Agent tab.
  AGENT_STATUS_FILTERS = %w[all awaiting_approval approved skipped failed].freeze

  rate_limit to: 5, within: 5.minutes, only: :enqueue_agent, with: -> {
    redirect_to settings_path(tab: "agent"), alert: t("agent_runs.controller.rate_limited")
  }

  # GET /settings
  # Renders the consolidated settings view with the requested active tab.
  #
  # @return [void]
  def show
    requested_tab = params[:tab].to_s
    @active_tab = VALID_TABS.include?(requested_tab) ? requested_tab : "diet"
    load_settings_collections
  end

  # PATCH /settings/household
  # Updates the singleton HouseholdSetting record (servings_multiplier and diet_guidelines).
  #
  # @return [void]
  def update_household
    @household_setting = HouseholdSetting.current

    if @household_setting.update(household_setting_params)
      redirect_to settings_path(tab: "diet"), notice: t("settings.diet.saved_notice")
    else
      @active_tab = "diet"
      load_settings_collections(preserve_household: true)
      render :show, status: :unprocessable_content
    end
  end

  # PATCH /settings/pantry
  # Toggles high-confidence auto-apply for Pantry Chat (`pantry_auto_apply_enabled`).
  #
  # @return [void]
  def update_pantry
    @household_setting = HouseholdSetting.current
    return_path = params[:return_to] == "pantry_chat" ? ai_chat_path(mode: "pantry") : settings_path(tab: "pantry")

    if @household_setting.update(pantry_setting_params)
      notice_key = @household_setting.pantry_auto_apply_enabled? ? "settings.pantry.auto_apply.enabled_notice" : "settings.pantry.auto_apply.paused_notice"
      redirect_to return_path, notice: t(notice_key)
    else
      @active_tab = "pantry"
      load_settings_collections(preserve_household: true)
      render :show, status: :unprocessable_content
    end
  end

  # PATCH /settings/agent
  # Toggles the Friday scheduled weekly planner autonomy flag (`auto_plan_enabled`).
  #
  # @return [void]
  def update_agent
    @household_setting = HouseholdSetting.current

    if @household_setting.update(agent_setting_params)
      notice_key = @household_setting.auto_plan_enabled? ? "settings.agent.enabled_notice" : "settings.agent.paused_notice"
      redirect_to settings_path(tab: "agent"), notice: t(notice_key)
    else
      @active_tab = "agent"
      load_settings_collections(preserve_household: true)
      render :show, status: :unprocessable_content
    end
  end

  # POST /settings/agent/enqueue
  # Enqueues WeeklyPlannerJob for PlanningWeek.upcoming if the quota guard permits it.
  #
  # @return [void]
  def enqueue_agent
    upcoming_week = PlanningWeek.upcoming
    guard_result = Agents::ScheduledRunGuard.new.check(
      target_week: upcoming_week,
      recover_stale: true,
      ignore_auto_plan_toggle: true
    )

    if guard_result.blocked?
      return redirect_to settings_path(tab: "agent"),
                         alert: t("agent_runs.skip_reasons.#{guard_result.skip_reason}")
    end

    WeeklyPlannerJob.perform_later(week_key: upcoming_week.key, force_when_disabled: true)
    redirect_to settings_path(tab: "agent"),
                notice: t("settings.agent.enqueued_notice", range: upcoming_week.formatted_range)
  end

  private

  # Loads only the collections required by the active settings tab.
  #
  # @param preserve_household [Boolean] Keep @household_setting with validation errors when re-rendering.
  # @return [void]
  def load_settings_collections(preserve_household: false)
    case @active_tab
    when "diet"
      @household_setting ||= HouseholdSetting.current unless preserve_household
    when "pantry"
      load_pantry_index(preserve_household: preserve_household)
    when "dishes"
      @dishes = Dish.includes(:ingredients).order(:name)
    when "agent"
      load_agent_tab(preserve_household: preserve_household)
    when "integrations"
      @api_keys = ApiKey.order(created_at: :desc)
      @api_key = ApiKey.new
      @return_to = "settings"
    end
  end

  # Loads active household pantry items, ad-hoc fridge leftovers, out-of-stock staples, and Quick Add catalog groups.
  #
  # @param preserve_household [Boolean] Keep @household_setting with validation errors when re-rendering.
  # @return [void]
  def load_pantry_index(preserve_household: false)
    @household_setting ||= HouseholdSetting.current unless preserve_household
    all_ingredients = Ingredient.order(:name).to_a
    active_items, out_of_stock_items = all_ingredients.partition(&:available_at_home?)
    @out_of_stock_staples = out_of_stock_items.select(&:pantry_staple?)
    @pantry_catalog_out_of_stock = out_of_stock_items
    @pantry_catalog_in_pantry = active_items
    @ad_hoc_pantry_items = PantryItem.in_pantry.ordered_for_pantry.to_a

    grouped = active_items.group_by(&:supermarket_section)
    ordered_keys = grouped.keys.sort_by { |section| Ingredient::SECTIONS.index(section) || Ingredient::SECTIONS.length }

    @pantry_sections = ordered_keys.each_with_object({}) { |section, hash| hash[section] = grouped[section] }
    @pantry_has_any_items = @pantry_sections.any? || @ad_hoc_pantry_items.any?
    @pantry_in_stock_count = active_items.count(&:in_stock?) + @ad_hoc_pantry_items.count(&:in_stock?)
    @pantry_low_stock_count = active_items.count(&:low_stock?) + @ad_hoc_pantry_items.count(&:low_stock?)
    @pantry_stale_count = active_items.count(&:stale_perishable?) + @ad_hoc_pantry_items.count(&:stale_perishable?)
  end

  # Loads autonomous schedule configuration, live quota guard for PlanningWeek.upcoming,
  # filterable run history, and the latest offline/live Eval Harness report.
  #
  # @param preserve_household [Boolean] Keep @household_setting with validation errors when re-rendering.
  # @return [void]
  def load_agent_tab(preserve_household: false)
    @household_setting ||= HouseholdSetting.current unless preserve_household
    @upcoming_week = PlanningWeek.upcoming
    @guard_result = Agents::ScheduledRunGuard.new.check(target_week: @upcoming_week)

    requested_status = params[:status].to_s
    @agent_status_filter = AGENT_STATUS_FILTERS.include?(requested_status) ? requested_status : "all"

    scope = AgentRun.recent
    scope = scope.where(status: @agent_status_filter) unless @agent_status_filter == "all"
    @recent_agent_runs = scope.limit(20).to_a
    @latest_eval_report = Agents::Evals::SuiteRunner.load_latest_report
  end

  # Permits strong parameters for HouseholdSetting using Rails 8 params.expect.
  #
  # @return [ActionController::Parameters]
  def household_setting_params
    params.expect(household_setting: [ :servings_multiplier, :diet_guidelines ])
  end

  # Permits strong parameters for toggling Pantry Chat auto-apply using Rails 8 params.expect.
  #
  # @return [ActionController::Parameters]
  def pantry_setting_params
    params.expect(household_setting: [ :pantry_auto_apply_enabled ])
  end

  # Permits strong parameters for toggling scheduled agent autonomy using Rails 8 params.expect.
  #
  # @return [ActionController::Parameters]
  def agent_setting_params
    params.expect(household_setting: [ :auto_plan_enabled ])
  end
end
