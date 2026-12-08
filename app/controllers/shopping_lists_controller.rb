# Handles the dedicated interactive Shopping List view (/shopping_list).
# Accessible in read-only/client-interactive mode without login so all household members
# can check off items, filter by market stop, and copy lists to WhatsApp from mobile.
class ShoppingListsController < ApplicationController
  allow_guest_access only: :show

  # Default household servings count for the shopping list view when no cookie is stored.
  DEFAULT_HOUSEHOLD_SERVINGS = 2

  # GET /shopping_list
  # Renders the interactive shopping list grouped into weekly fresh stops and pantry staples
  # for the requested (or smart-default) PlanningWeek, clamping guests to accessible weeks.
  #
  # @return [void]
  def show
    @servings = resolve_servings
    @current_week = PlanningWeek.current
    @upcoming_week = PlanningWeek.upcoming
    @week = PlanningWeek.parse_strict(params[:week]) || PlanningWeek.default_for_planning
    @week = PlanningWeek.default_for_planning if !authenticated? && !@week.guest_accessible?

    current_plans = MealPlan.with_dishes_and_ingredients.in_week(@week).to_a
    @grouped_list = ShoppingListGenerator.new(servings: @servings, meal_plans: current_plans).generate_grouped
    @fresh_sections = @grouped_list[:fresh]
    @pantry_sections = @grouped_list[:pantry]
    @pantry_in_stock_sections = @grouped_list[:pantry_in_stock]
    @fresh_count = @grouped_list[:fresh_count]
    @pantry_count = @grouped_list[:pantry_count]
    @pantry_in_stock_count = @grouped_list[:pantry_in_stock_count]
    @total_count = @grouped_list[:total_count]
    @is_future_week = @week.start_date > @current_week.start_date
    @week_key = @week.key
    @sync_enabled = authenticated?
    if @sync_enabled
      snapshot = ShoppingListCheckoff.snapshot_for_week(@week_key)
      @initial_checkoffs = snapshot[:checkoffs]
      @initial_etag = snapshot[:etag]
      @rendered_at = Time.current.utc.iso8601(3)
    else
      @initial_checkoffs = {}
      @initial_etag = nil
      @rendered_at = nil
    end
  end

  private

  # Resolves household servings from query parameter or persisted cookie, falling back safely.
  #
  # @return [Integer]
  def resolve_servings
    if params[:servings].present?
      requested = params[:servings].to_i
      if requested.between?(1, ShoppingListGenerator::MAX_SERVINGS)
        cookies[:shopping_servings] = {
          value: requested.to_s,
          expires: 60.days.from_now,
          same_site: :lax,
          secure: request.ssl?
        }
        return requested
      end
    end

    current_household_servings
  end
end
