require "rails_helper"

RSpec.describe "MealPlans", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:dish) { Dish.create!(name: "Carne molida con papas", category: "Lunch") }
  let!(:dinner_dish) { Dish.create!(name: "Pescado con arroz y aguacate", category: "Dinner") }

  describe "GET /" do
    it "renders day view on today by default and supports week view navigation via ?week=" do
      travel_to Date.new(2026, 11, 30) do
        get root_path
        expect(response).to have_http_status(:success)
        expect(response.body).to include(I18n.t("meal_plans.index.view_day"))
        expect(response.body).to include("Semana 49")

        get root_path(view: "week", week: "2026-W50")
        expect(response).to have_http_status(:success)
        expect(response.body).to include("Semana 50")
        expect(response.body).to include(I18n.t("meal_plans.index.badge_upcoming"))
        expect(response.body).to include(shopping_list_path(week: "2026-W50"))
      end
    end

    it "shows next Monday's dishes and defrost alert in Sunday's tomorrow radar" do
      chicken = Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería")
      DishIngredient.create!(dish: dish, ingredient: chicken, suggested_quantity: "200g")
      MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dish)

      travel_to Date.new(2026, 12, 6) do
        get root_path
        expect(response).to have_http_status(:success)
        expect(response.body).to include("Carne molida con papas")
        expect(response.body).to include("Pechuga de pollo")
      end
    end

    it "clamps guest access to current and upcoming week only", :unauthenticated do
      MealPlan.create!(date: Date.new(2026, 11, 23), lunch_dish: dish)
      MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dinner_dish)

      travel_to Date.new(2026, 11, 30) do
        get root_path(view: "week", week: "2026-W48")
        expect(response).to have_http_status(:success)
        expect(response.body).to include("Semana 49")
        expect(response.body).not_to include("Carne molida con papas")

        get root_path(view: "week", week: "2026-W50")
        expect(response).to have_http_status(:success)
        expect(response.body).to include("Semana 50")
        expect(response.body).to include("Pescado con arroz y aguacate")
        expect(response.body).not_to include(I18n.t("meal_plans.index.copy_previous_week"))

        MealPlan.create!(date: Date.new(2026, 12, 14), lunch_dish: dish)
        get root_path(view: "day", date: "2026-12-13")
        expect(response).to have_http_status(:success)
        expect(response.body).not_to include("tomorrow-radar-strip")
        expect(response.body).not_to include("Carne molida con papas")
      end
    end
  end

  describe "PATCH /meal_plans/update_day" do
    it "updates the meal plan for a specific date without affecting other weeks" do
      patch update_day_meal_plans_path, params: {
        date: "2026-12-07",
        lunch_dish_id: dish.id,
        dinner_dish_id: nil,
        view: "day"
      }
      expect(response).to redirect_to(root_path(view: "day", date: "2026-12-07"))

      plan = MealPlan.find_by!(date: Date.new(2026, 12, 7))
      expect(plan.lunch_dish).to eq(dish)
      expect(plan.dinner_dish).to be_nil
    end
  end

  describe "PATCH /meal_plans/update_week" do
    it "saves all modified dates of the selected week atomically without modifying other weeks" do
      MealPlan.create!(date: Date.new(2026, 11, 30), lunch_dish: dish)

      patch update_week_meal_plans_path, params: {
        week: "2026-W50",
        days: {
          "2026-12-07" => { lunch_dish_id: dinner_dish.id, dinner_dish_id: dish.id },
          "2026-12-08" => { lunch_dish_id: dish.id, dinner_dish_id: "" }
        }
      }

      expect(response).to redirect_to(root_path(view: "week", week: "2026-W50"))
      expect(MealPlan.find_by!(date: Date.new(2026, 12, 7)).lunch_dish).to eq(dinner_dish)
      expect(MealPlan.find_by!(date: Date.new(2026, 12, 7)).dinner_dish).to eq(dish)
      expect(MealPlan.find_by!(date: Date.new(2026, 12, 8)).lunch_dish).to eq(dish)
      expect(MealPlan.find_by!(date: Date.new(2026, 11, 30)).lunch_dish).to eq(dish)
    end

    it "rejects dates outside the selected week" do
      patch update_week_meal_plans_path, params: {
        week: "2026-W50",
        days: {
          "2026-11-30" => { lunch_dish_id: dish.id, dinner_dish_id: "" }
        }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(MealPlan.find_by(date: Date.new(2026, 11, 30))).to be_nil
    end
  end

  describe "POST /meal_plans/copy_previous_week" do
    it "copies dishes from the previous week into empty slots of the target week" do
      MealPlan.create!(date: Date.new(2026, 11, 30), lunch_dish: dish, dinner_dish: dinner_dish)
      MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dinner_dish)

      post copy_previous_week_meal_plans_path, params: { week: "2026-W50" }

      expect(response).to redirect_to(root_path(view: "week", week: "2026-W50"))
      next_mon = MealPlan.find_by!(date: Date.new(2026, 12, 7))
      expect(next_mon.lunch_dish).to eq(dinner_dish)
      expect(next_mon.dinner_dish).to eq(dinner_dish)
    end
  end
end
