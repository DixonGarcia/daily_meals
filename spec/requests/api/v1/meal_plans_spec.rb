require "rails_helper"

RSpec.describe "Api::V1::MealPlans", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:api_key) { ApiKey.create!(name: "Test Client") }
  let(:token) { api_key.token }

  let!(:dish_lunch) { Dish.create!(name: "Chilaquiles", category: "Breakfast") }
  let!(:dish_dinner) { Dish.create!(name: "Quesadillas", category: "Dinner") }

  describe "GET /api/v1/meal_plans" do
    context "without authorization" do
      it "returns unauthorized status" do
        get api_v1_meal_plans_path
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context "with valid token" do
      let!(:chicken) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería") }
      let!(:rice) { Ingredient.create!(name: "Arroz blanco", supermarket_section: "Víveres") }

      before do
        DishIngredient.create!(dish: dish_lunch, ingredient: chicken, suggested_quantity: "90g")
        DishIngredient.create!(dish: dish_lunch, ingredient: rice, suggested_quantity: "160g")
        MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dish_lunch, dinner_dish: dish_dinner)
      end

      it "returns week-scoped meal plans with date, day_of_week, nested dishes, ingredients, and defrost_items" do
        get api_v1_meal_plans_path(week: "2026-W50"), headers: { "Authorization" => "Bearer #{token}" }
        expect(response).to have_http_status(:ok)

        json = JSON.parse(response.body)
        expect(json["week"]).to eq("2026-W50")
        expect(json["start_date"]).to eq("2026-12-07")
        expect(json["end_date"]).to eq("2026-12-13")

        monday_plan = json["days"].find { |p| p["date"] == "2026-12-07" }
        expect(monday_plan["day_of_week"]).to eq("Monday")
        expect(monday_plan["lunch_dish_id"]).to eq(dish_lunch.id)
        expect(monday_plan["dinner_dish_id"]).to eq(dish_dinner.id)
        expect(monday_plan["lunch_cooked"]).to be(true)
        expect(monday_plan["dinner_cooked"]).to be(true)
        expect(monday_plan.dig("lunch_dish", "name")).to eq("Chilaquiles")
        expect(monday_plan.dig("lunch_dish", "ingredients")).to include(
          { "name" => "Pechuga de pollo", "quantity" => "90g", "supermarket_section" => "Carnicería" }
        )
        expect(monday_plan["defrost_items"]).to eq([ "Pechuga de pollo" ])
      end

      it "exposes false cooked flags and excludes skipped dishes from defrost_items" do
        MealPlan.find_by!(date: Date.new(2026, 12, 7)).update!(lunch_cooked: false)

        get api_v1_meal_plans_path(week: "2026-W50"), headers: { "Authorization" => "Bearer #{token}" }
        expect(response).to have_http_status(:ok)

        json = JSON.parse(response.body)
        monday_plan = json["days"].find { |p| p["date"] == "2026-12-07" }
        expect(monday_plan["lunch_cooked"]).to be(false)
        expect(monday_plan["dinner_cooked"]).to be(true)
        expect(monday_plan["defrost_items"]).to eq([])
      end

      it "exposes slot exception fields and excludes exception slots from defrost_items" do
        MealPlan.create!(
          date: Date.new(2026, 12, 10),
          lunch_exception_kind: "eating_out",
          lunch_exception_label: "Fuera de casa",
          dinner_exception_kind: "delivery",
          dinner_exception_label: "Pedido"
        )

        get api_v1_meal_plans_path(week: "2026-W50"), headers: { "Authorization" => "Bearer #{token}" }
        expect(response).to have_http_status(:ok)

        json = JSON.parse(response.body)
        thursday_plan = json["days"].find { |p| p["date"] == "2026-12-10" }
        expect(thursday_plan["lunch_dish_id"]).to be_nil
        expect(thursday_plan["lunch_exception_kind"]).to eq("eating_out")
        expect(thursday_plan["lunch_exception_label"]).to eq("Fuera de casa")
        expect(thursday_plan["dinner_exception_kind"]).to eq("delivery")
        expect(thursday_plan["dinner_exception_label"]).to eq("Pedido")
        expect(thursday_plan["defrost_items"]).to eq([])
      end
    end
  end

  describe "POST /api/v1/meal_plans/import" do
    let(:import_payload) do
      {
        week: "2026-W50",
        meal_plan: [
          { day: "Monday", lunch_dish_id: dish_lunch.id, dinner_dish_id: dish_dinner.id },
          { date: "2026-12-08", lunch_dish_id: nil, dinner_dish_id: dish_dinner.id }
        ]
      }
    end

    context "with valid parameters" do
      it "updates the target week's meal plans" do
        post import_api_v1_meal_plans_path,
             params: import_payload.to_json,
             headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" }

        expect(response).to have_http_status(:ok)

        monday_plan = MealPlan.find_by!(date: Date.new(2026, 12, 7))
        expect(monday_plan.lunch_dish_id).to eq(dish_lunch.id)
        expect(monday_plan.dinner_dish_id).to eq(dish_dinner.id)

        tuesday_plan = MealPlan.find_by!(date: Date.new(2026, 12, 8))
        expect(tuesday_plan.lunch_dish_id).to be_nil
        expect(tuesday_plan.dinner_dish_id).to eq(dish_dinner.id)
      end
    end

    context "with out-of-week date or invalid day in payload" do
      it "rolls back updates and returns unprocessable_content" do
        bad_payload = {
          week: "2026-W50",
          meal_plan: [
            { date: "2026-11-30", lunch_dish_id: dish_lunch.id, dinner_dish_id: nil }
          ]
        }

        expect {
          post import_api_v1_meal_plans_path,
               params: bad_payload.to_json,
               headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" }
        }.not_to change(MealPlan, :count)

        expect(response).to have_http_status(:unprocessable_content)
      end

      it "rejects malformed week parameter instead of mutating current week" do
        bad_week_payload = {
          week: "2026-W99",
          meal_plan: [
            { day: "Monday", lunch_dish_id: dish_lunch.id, dinner_dish_id: nil }
          ]
        }

        expect {
          post import_api_v1_meal_plans_path,
               params: bad_week_payload.to_json,
               headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" }
        }.not_to change(MealPlan, :count)

        expect(response).to have_http_status(:unprocessable_content)
      end
    end
  end
end
