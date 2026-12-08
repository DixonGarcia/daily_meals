# Owner-only controller for triggering, inspecting, approving, and discarding
# Autonomous Weekly Planner Agent runs (Variant 2: Dedicated View + Split Inspector).
class AgentRunsController < ApplicationController
  before_action :set_agent_run, only: %i[show approve discard]

  rate_limit to: 5, within: 5.minutes, only: :create, with: -> {
    redirect_to agent_runs_path, alert: t("agent_runs.controller.rate_limited")
  }

  # GET /agent_runs
  # Lists recent autonomous planner runs and renders the on-demand trigger form.
  #
  # @return [void]
  def index
    @agent_runs = AgentRun.recent.limit(20).to_a
    @self_corrected_run_ids = AgentStep.where(agent_run_id: @agent_runs.map(&:id), self_correction: true)
                                       .distinct
                                       .pluck(:agent_run_id)
                                       .to_set
    @current_week = PlanningWeek.current
    @upcoming_week = PlanningWeek.upcoming
    @default_target_week = PlanningWeek.parse_strict(params[:week]) || PlanningWeek.default_for_planning
  end

  # GET /agent_runs/:id
  # Renders Variant 2 Dedicated View + Split Inspector (editable Mon-Sun draft + step timeline).
  #
  # @return [void]
  def show
    @agent_steps = @agent_run.agent_steps.to_a
    @draft_by_day = Array(@agent_run.draft_plan).index_by { |entry| (entry["day"] || entry[:day]).to_s }

    if @agent_run.editable?
      @dishes = Dish.order(:name).to_a
      @dishes_by_id = @dishes.index_by(&:id)
    elsif @agent_run.approved? || @agent_run.discarded?
      referenced_ids = @draft_by_day.values.flat_map { |e| [ e["lunch_dish_id"], e["dinner_dish_id"] ] }.compact.uniq
      @dishes = []
      @dishes_by_id = referenced_ids.any? ? Dish.where(id: referenced_ids).index_by(&:id) : {}
    else
      @dishes = []
      @dishes_by_id = {}
    end
  end

  # POST /agent_runs
  # Executes the bounded Agents::Runner for the requested target week and redirects to its Inspector view.
  #
  # @return [void]
  def create
    run_params = agent_run_params
    target_week = PlanningWeek.parse_strict(run_params[:target_week_key]) || PlanningWeek.default_for_planning

    parameters = {
      "days_scope" => run_params[:days_scope].presence || "full_week",
      "prioritize_pantry" => run_params.key?(:prioritize_pantry) ? run_params[:prioritize_pantry] : true,
      "avoid_repetition" => run_params.key?(:avoid_repetition) ? run_params[:avoid_repetition] : true,
      "include_lunch" => true,
      "include_dinner" => true
    }

    AgentRun.recover_stale_running!

    agent_run = Agents::Runner.new.run!(
      target_week: target_week,
      goal_prompt: run_params[:goal_prompt].to_s,
      parameters: parameters,
      trigger: "manual"
    )

    if agent_run.awaiting_approval?
      redirect_to agent_run_path(agent_run), notice: t("agent_runs.controller.draft_ready")
    else
      redirect_to agent_run_path(agent_run), alert: t("agent_runs.controller.run_failed")
    end
  rescue ActiveRecord::RecordNotUnique
    redirect_to agent_runs_path(week: target_week.key), alert: t("agent_runs.skip_reasons.already_running")
  end

  # POST /agent_runs/:id/approve
  # Atomically applies the agent's weekly draft (with optional owner edits) to meal_plans.
  #
  # @return [void]
  def approve
    unless @agent_run.awaiting_approval?
      return redirect_to agent_run_path(@agent_run), alert: t("agent_runs.controller.not_awaiting_approval")
    end

    if Agents::DraftApprovalService.new.approve!(agent_run: @agent_run, plan_overrides: permitted_plan_overrides)
      redirect_to root_path(view: "week", week: @agent_run.target_week_key),
                  notice: t("agent_runs.controller.approved", week: @agent_run.target_week.formatted_range)
    else
      redirect_to agent_run_path(@agent_run), alert: t("agent_runs.controller.approve_error")
    end
  end

  # DELETE /agent_runs/:id/discard
  # Discards an awaiting_approval draft without writing to meal_plans.
  #
  # @return [void]
  def discard
    unless @agent_run.awaiting_approval?
      return redirect_to agent_run_path(@agent_run), alert: t("agent_runs.controller.not_awaiting_approval")
    end

    Agents::DraftApprovalService.new.discard!(agent_run: @agent_run)
    redirect_to root_path, notice: t("agent_runs.controller.discarded")
  end

  private

  # Finds the target AgentRun by ID.
  #
  # @return [void]
  def set_agent_run
    @agent_run = AgentRun.includes(:agent_steps).find(params.expect(:id))
  end

  # Strongly permits trigger form parameters using Rails 8 params.expect.
  #
  # @return [ActionController::Parameters]
  def agent_run_params
    return ActionController::Parameters.new unless params[:agent_run].present?

    params.expect(agent_run: [ :target_week_key, :goal_prompt, :days_scope, :prioritize_pantry, :avoid_repetition ])
  end

  # Safely extracts optional weekday dish overrides submitted from the editable draft review form.
  #
  # @return [Hash{String => Hash}, nil]
  def permitted_plan_overrides
    raw = params[:plan_overrides]
    return nil unless raw.is_a?(ActionController::Parameters) || raw.is_a?(Hash)

    valid_days = raw.keys.map(&:to_s).select { |day| MealPlan::DAYS_OF_WEEK.include?(day) }
    return nil if valid_days.empty?

    schema = valid_days.each_with_object({}) do |day, hash|
      hash[day.to_sym] = [ :lunch_dish_id, :dinner_dish_id ]
    end
    permitted = params.expect(plan_overrides: [ schema ])

    valid_days.each_with_object({}) do |day, out|
      attrs = permitted[day]
      next unless attrs

      out[day] = {
        "lunch_dish_id" => attrs[:lunch_dish_id],
        "dinner_dish_id" => attrs[:dinner_dish_id]
      }
    end
  end
end
