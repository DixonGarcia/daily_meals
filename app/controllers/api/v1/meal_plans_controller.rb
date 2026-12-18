# API controller to expose and import week-scoped dated meal plans programmatically.
# Enriches each day with nested dish details, ingredients, and overnight defrost items
# so a single HTTP call can power daily Telegram/WhatsApp household notifications.
class Api::V1::MealPlansController < Api::V1::BaseController
  # GET /api/v1/meal_plans
  # Returns dated meal plans for the requested ISO week (default: current week),
  # including nested lunch/dinner dishes, ingredients, and defrost items.
  #
  # @return [void]
  def index
    week = params[:week].present? ? PlanningWeek.parse(params[:week]) : PlanningWeek.current
    plans_by_date = MealPlan.for_week(week)

    days_payload = week.dates.map do |date|
      plan = plans_by_date[date]
      {
        id: plan.id,
        date: date.iso8601,
        day_of_week: plan.day_of_week,
        lunch_dish_id: plan.lunch_dish_id,
        dinner_dish_id: plan.dinner_dish_id,
        lunch_cooked: plan.lunch_cooked?,
        dinner_cooked: plan.dinner_cooked?,
        lunch_exception_kind: plan.lunch_exception_kind,
        lunch_exception_label: plan.slot_exception_label("lunch"),
        dinner_exception_kind: plan.dinner_exception_kind,
        dinner_exception_label: plan.slot_exception_label("dinner"),
        lunch_dish: serialize_dish(plan.lunch_dish),
        dinner_dish: serialize_dish(plan.dinner_dish),
        defrost_items: plan.defrost_ingredient_names
      }
    end

    render json: {
      week: week.key,
      start_date: week.start_date.iso8601,
      end_date: week.end_date.iso8601,
      days: days_payload
    }
  end

  # POST /api/v1/meal_plans/import
  # Imports week-scoped meal plan entries atomically inside a transaction.
  #
  # @return [void]
  def import
    week = if params[:week].present?
      PlanningWeek.parse_strict(params[:week])
    else
      PlanningWeek.current
    end
    return render json: { error: "Invalid week parameter" }, status: :unprocessable_content unless week

    meal_plan_payload = params.expect(meal_plan: [ [ :date, :day, :lunch_dish_id, :dinner_dish_id ] ])

    if MealPlan.import_schedule!(meal_plan_payload, week: week)
      render json: { status: "success", week: week.key }, status: :ok
    else
      render json: { error: "Failed to import meal plan" }, status: :unprocessable_content
    end
  end

  private

  # Serializes a Dish with its ingredients and supermarket sections for API consumers.
  #
  # @param dish [Dish, nil]
  # @return [Hash, nil]
  def serialize_dish(dish)
    return nil unless dish

    {
      id: dish.id,
      name: dish.name,
      ingredients: dish.dish_ingredients.map do |di|
        {
          name: di.ingredient.name,
          quantity: di.suggested_quantity,
          supermarket_section: di.ingredient.supermarket_section
        }
      end
    }
  end
end
