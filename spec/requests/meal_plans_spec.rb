require "rails_helper"

RSpec.describe "MealPlans", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:dish) { Dish.create!(name: "Carne molida con papas", category: "Lunch") }
  let!(:dinner_dish) { Dish.create!(name: "Pescado con arroz y aguacate", category: "Dinner") }

  describe "GET /" do
    it "renders day view on today by default with unified calendar bar and supports week view navigation via ?week=" do
      travel_to Date.new(2026, 11, 30) do
        get root_path
        expect(response).to have_http_status(:success)
        expect(response.body).to include("calendar-unified-bar")
        expect(response.body).to include(I18n.t("meal_plans.index.view_day"))
        expect(response.body).to include(I18n.t("meal_plans.index.view_week"))
        expect(response.body).to include("Sem. 49")
        expect(response.body).to include(I18n.t("meal_plans.index.jump_next_week"))
        expect(response.body).not_to include(I18n.t("meal_plans.index.jump_today"))
        expect(response.body).not_to include("ai-copilot-panel")
        expect(response.body).not_to include("mobile-quick-jumps")
        expect(response.body).not_to include("shopping-summary-card")
        expect(response.body).to include(ai_chat_path)

        # Viewing another day in the current week shows "← Hoy"
        get root_path(view: "day", date: "2026-12-02")
        expect(response).to have_http_status(:success)
        expect(response.body).to include(I18n.t("meal_plans.index.jump_today"))
        expect(response.body).not_to include(I18n.t("meal_plans.index.jump_next_week"))

        get root_path(view: "week", week: "2026-W50")
        expect(response).to have_http_status(:success)
        expect(response.body).to include("Sem. 50")
        expect(response.body).to include(I18n.t("meal_plans.index.badge_upcoming"))
        expect(response.body).to include(I18n.t("meal_plans.index.jump_today"))
        expect(response.body).to include(shopping_list_path)
        expect(response.body).to include(ai_chat_path(week: "2026-W50"))
        expect(response.body).not_to include("ai-copilot-panel")
        expect(response.body).not_to include("shopping-summary-card")
        expect(response.body).not_to include("day-header-icon")
      end
    end

    it "uses the 4-tier Biteclub typography scale without font-weight 800 or 850" do
      css = Rails.root.join("app/assets/stylesheets/application.css").read
      expect(css).not_to match(/font-weight:\s*8(?:00|50)\b/)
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

    it "omits skipped dishes from tomorrow radar strip and renders cooked toggles in day and week views without nested forms" do
      chicken = Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería")
      DishIngredient.create!(dish: dish, ingredient: chicken, suggested_quantity: "200g")
      MealPlan.create!(date: Date.new(2026, 12, 6), lunch_dish: dish, lunch_cooked: false, dinner_dish: dinner_dish, dinner_cooked: true)
      MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dish, lunch_cooked: false)

      travel_to Date.new(2026, 12, 6) do
        get root_path
        expect(response).to have_http_status(:success)
        expect(response.body).to include("meal-slot-skipped")
        expect(response.body).to include(toggle_slot_cooked_meal_plans_path)
        expect(response.body).to include(I18n.t("meal_plans.index.tomorrow_empty"))
        expect(response.body).not_to include(I18n.t("meal_plans.index.defrost_alert", items: "Pechuga de pollo"))

        get root_path(view: "week", week: "2026-W49")
        expect(response).to have_http_status(:success)
        expect(response.body).to include("days[2026-12-06][lunch_cooked]")
        # Ensure no nested form inside #weekly-meal-plan-form
        doc = Nokogiri::HTML(response.body)
        weekly_form = doc.at_css("#weekly-meal-plan-form")
        expect(weekly_form).to be_present
        expect(weekly_form.css("form")).to be_empty
      end
    end

    it "clamps guest access to current and upcoming week only", :unauthenticated do
      MealPlan.create!(date: Date.new(2026, 11, 23), lunch_dish: dish)
      MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dinner_dish)

      travel_to Date.new(2026, 11, 30) do
        get root_path(view: "week", week: "2026-W48")
        expect(response).to have_http_status(:success)
        expect(response.body).to include("Sem. 49")
        expect(response.body).to include(I18n.t("meal_plans.index.jump_next_week"))
        expect(response.body).not_to include("Carne molida con papas")

        get root_path(view: "week", week: "2026-W50")
        expect(response).to have_http_status(:success)
        expect(response.body).to include("Sem. 50")
        expect(response.body).to include(I18n.t("meal_plans.index.jump_today"))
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

    it "resets lunch_cooked and dinner_cooked to true when their dish changes" do
      plan = MealPlan.create!(
        date: Date.new(2026, 12, 7),
        lunch_dish: dish,
        lunch_cooked: false,
        dinner_dish: dinner_dish,
        dinner_cooked: false
      )

      patch update_day_meal_plans_path, params: {
        date: "2026-12-07",
        lunch_dish_id: dinner_dish.id,
        dinner_dish_id: dinner_dish.id,
        view: "day"
      }

      plan.reload
      expect(plan.lunch_dish).to eq(dinner_dish)
      expect(plan.lunch_cooked?).to be(true)
      expect(plan.dinner_dish).to eq(dinner_dish)
      expect(plan.dinner_cooked?).to be(false)
    end
  end

  describe "PATCH /meal_plans/toggle_slot_cooked" do
    it "toggles lunch_cooked between true and false and redirects back preserving view and date" do
      plan = MealPlan.create!(date: Date.new(2026, 11, 30), lunch_dish: dish, dinner_dish: dinner_dish)

      patch toggle_slot_cooked_meal_plans_path, params: { date: "2026-11-30", slot: "lunch", view: "day" }
      expect(response).to redirect_to(root_path(view: "day", date: "2026-11-30"))
      expect(plan.reload.lunch_cooked?).to be(false)
      expect(plan.dinner_cooked?).to be(true)

      patch toggle_slot_cooked_meal_plans_path, params: { date: "2026-11-30", slot: "lunch", view: "day" }
      expect(response).to redirect_to(root_path(view: "day", date: "2026-11-30"))
      expect(plan.reload.lunch_cooked?).to be(true)
    end

    it "redirects with alert when slot has no assigned dish or invalid slot/date" do
      MealPlan.create!(date: Date.new(2026, 11, 30), lunch_dish: nil, dinner_dish: dinner_dish)

      patch toggle_slot_cooked_meal_plans_path, params: { date: "2026-11-30", slot: "lunch", view: "day" }
      expect(response).to redirect_to(root_path(view: "day", date: "2026-11-30"))
      expect(flash[:alert]).to be_present

      patch toggle_slot_cooked_meal_plans_path, params: { date: "2026-11-30", slot: "snack", view: "day" }
      expect(response).to redirect_to(root_path(view: "day", date: "2026-11-30"))
      expect(flash[:alert]).to be_present

      patch toggle_slot_cooked_meal_plans_path, params: { date: "not-a-date", slot: "lunch", view: "day" }
      expect(flash[:alert]).to be_present

      patch toggle_slot_cooked_meal_plans_path, params: { date: "2026-12-10", slot: "lunch", view: "day" }
      expect(flash[:alert]).to be_present
    end

    it "resets lunch_cooked to true when replacing a skipped dish in update_week even if lunch_cooked=0 is sent" do
      plan = MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dish, lunch_cooked: false)

      patch update_week_meal_plans_path, params: {
        week: "2026-W50",
        days: {
          "2026-12-07" => { lunch_dish_id: dinner_dish.id, lunch_cooked: "0", dinner_dish_id: "" }
        }
      }

      expect(response).to redirect_to(root_path(view: "week", week: "2026-W50"))
      expect(plan.reload.lunch_dish).to eq(dinner_dish)
      expect(plan.lunch_cooked?).to be(true)
    end
  end

  describe "PATCH /meal_plans/update_week" do
    it "saves all modified dates of the selected week atomically without modifying other weeks" do
      MealPlan.create!(date: Date.new(2026, 11, 30), lunch_dish: dish)

      patch update_week_meal_plans_path, params: {
        week: "2026-W50",
        days: {
          "2026-12-07" => { lunch_dish_id: dinner_dish.id, dinner_dish_id: dish.id, lunch_cooked: "0", dinner_cooked: "1" },
          "2026-12-08" => { lunch_dish_id: dish.id, dinner_dish_id: "" }
        }
      }

      expect(response).to redirect_to(root_path(view: "week", week: "2026-W50"))
      mon = MealPlan.find_by!(date: Date.new(2026, 12, 7))
      expect(mon.lunch_dish).to eq(dinner_dish)
      expect(mon.lunch_cooked?).to be(false)
      expect(mon.dinner_dish).to eq(dish)
      expect(mon.dinner_cooked?).to be(true)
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

  describe "Slot exceptions rendering & updates (FEAT-28)" do
    before do
      MealPlan.create!(
        date: Date.new(2026, 12, 3),
        lunch_exception_kind: "eating_out",
        lunch_exception_label: "Fuera de casa",
        dinner_exception_kind: "delivery",
        dinner_exception_label: "Pedido · Pizza"
      )
    end

    it "renders exception labels with tonal Variant 1 styling in Day View, Tomorrow Radar, and Week View without nested forms" do
      travel_to Date.new(2026, 12, 2) do
        get root_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Fuera de casa")
        expect(response.body).to include("Pedido · Pizza")

        get root_path(view: "day", date: "2026-12-03")
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("meal-slot-exception")
        expect(response.body).to include("Fuera de casa")
        expect(response.body).to include("Pedido · Pizza")
        expect(response.body).to include(I18n.t("meal_plans.index.exception_no_shopping_badge"))

        get root_path(view: "week", week: "2026-W49")
        expect(response).to have_http_status(:ok)
        doc = Nokogiri::HTML(response.body)
        expect(doc.at_css(".meal-slot-exception")).to be_present
        expect(doc.at_css(".week-slot-exception-pill").text).to include("Fuera de casa")
        expect(doc.at_css("#weekly-meal-plan-form").css("form")).to be_empty
      end
    end

    it "renders exception labels read-only for unauthenticated guests without writing to the DB", :unauthenticated do
      travel_to Date.new(2026, 12, 3) do
        expect {
          get root_path(view: "day", date: "2026-12-03")
        }.not_to change(HouseholdSetting, :count)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("meal-slot-exception")
        expect(response.body).to include("Fuera de casa")
        expect(response.body).to include("Pedido · Pizza")
      end
    end

    it "clears a slot exception when the owner assigns a dish via PATCH /meal_plans/update_day" do
      patch update_day_meal_plans_path, params: {
        date: "2026-12-03",
        view: "day",
        lunch_dish_id: dish.id,
        dinner_dish_id: ""
      }

      expect(response).to redirect_to(root_path(view: "day", date: "2026-12-03"))
      plan = MealPlan.find_by!(date: Date.new(2026, 12, 3))
      expect(plan.lunch_dish).to eq(dish)
      expect(plan.lunch_exception?).to be(false)
      expect(plan.dinner_exception?).to be(true)
    end
  end
end
