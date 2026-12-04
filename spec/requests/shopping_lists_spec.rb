require "rails_helper"

RSpec.describe "ShoppingLists", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:chicken) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería", pantry_staple: false) }
  let!(:potato) { Ingredient.create!(name: "Papa", supermarket_section: "Verdulería", pantry_staple: false) }
  let!(:olive_oil) { Ingredient.create!(name: "Aceite de oliva", supermarket_section: "Despensa", pantry_staple: true) }

  let!(:dish) do
    record = Dish.create!(name: "Pollo con papas", categories: [ "Lunch", "Dinner" ])
    DishIngredient.create!(dish: record, ingredient: chicken, suggested_quantity: "90g")
    DishIngredient.create!(dish: record, ingredient: potato, suggested_quantity: "360g")
    DishIngredient.create!(dish: record, ingredient: olive_oil, suggested_quantity: "15ml")
    record
  end

  describe "GET /shopping_list (public guest access)", unauthenticated: true do
    before do
      travel_to Date.new(2026, 11, 30)
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday("Monday"), lunch_dish: dish)
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday("Tuesday"), lunch_dish: dish)
    end

    after { travel_back }

    it "renders the interactive shopping list without login using default 2 servings" do
      get shopping_list_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("shopping_lists.show.title"))
      expect(response.body).to include("Pechuga de pollo")
      # 90g * 2 days * 2 servings = 360g
      expect(response.body).to include("360g")
      # 360g * 2 days * 2 servings = 1440g => 1.44 kg
      expect(response.body).to include("1.44 kg")
      # Pantry staple separated into pantry tab
      expect(response.body).to include("Aceite de oliva")
      expect(response.body).to include("60ml")
      expect(response.body).to include(I18n.t("shopping_lists.show.copy_whatsapp"))
    end

    it "scales quantities via ?servings=3 and persists the cookie for subsequent requests" do
      get shopping_list_path(servings: 3)

      expect(response).to have_http_status(:ok)
      # 90g * 2 days * 3 servings = 540g
      expect(response.body).to include("540g")
      expect(cookies["shopping_servings"]).to eq("3")

      get shopping_list_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("540g")
    end

    it "falls back safely when servings param is out of bounds" do
      get shopping_list_path(servings: 99)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("360g")
    end
  end

  describe "GET /shopping_list when an ingredient is used in 3 or more dishes", unauthenticated: true do
    let!(:dish_2) do
      record = Dish.create!(name: "Pollo con arroz y brócoli", categories: [ "Lunch" ])
      DishIngredient.create!(dish: record, ingredient: chicken, suggested_quantity: "90g")
      record
    end
    let!(:dish_3) do
      record = Dish.create!(name: "Pollo con yuca y ensalada", categories: [ "Dinner" ])
      DishIngredient.create!(dish: record, ingredient: chicken, suggested_quantity: "90g")
      record
    end

    before do
      travel_to Date.new(2026, 11, 30)
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday("Monday"), lunch_dish: dish, dinner_dish: dish_2)
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday("Tuesday"), lunch_dish: dish_3)
    end

    after { travel_back }

    it "renders a compact collapsible meal count toggle instead of a wall of dish names" do
      get shopping_list_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("shopping-usage-toggle")
      expect(response.body).to include(I18n.t("shopping_lists.show.used_in_meals", count: 3))
    end
  end

  describe "GET /shopping_list when no meals are planned", unauthenticated: true do
    it "displays the empty state message" do
      get shopping_list_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("shopping_lists.show.empty_title"))
    end
  end

  describe "week awareness, Fri-Sun default, servings preservation, and guest clamping" do
    let!(:salmon) { Ingredient.create!(name: "Salmón", supermarket_section: "Carnicería", pantry_staple: false) }
    let!(:next_week_dish) do
      record = Dish.create!(name: "Salmón al horno", categories: [ "Dinner" ])
      DishIngredient.create!(dish: record, ingredient: salmon, suggested_quantity: "150g")
      record
    end
    let!(:past_ingredient) { Ingredient.create!(name: "Atún fresco", supermarket_section: "Carnicería", pantry_staple: false) }
    let!(:past_week_dish) do
      record = Dish.create!(name: "Atún a la plancha", categories: [ "Lunch" ])
      DishIngredient.create!(dish: record, ingredient: past_ingredient, suggested_quantity: "200g")
      record
    end

    before do
      MealPlan.create!(date: Date.new(2026, 11, 23), lunch_dish: past_week_dish) # 2026-W48
      MealPlan.create!(date: Date.new(2026, 11, 30), lunch_dish: dish)           # 2026-W49
      MealPlan.create!(date: Date.new(2026, 12, 7), dinner_dish: next_week_dish) # 2026-W50
    end

    it "defaults to upcoming week on Friday-Sunday and renders both week tabs", :unauthenticated do
      travel_to Date.new(2026, 12, 4) do # Friday of W49
        get shopping_list_path

        expect(response).to have_http_status(:ok)
        expect(response.body).to include('data-week-key="2026-W50"')
        expect(response.body).to include("Salmón")
        expect(response.body).not_to include("Pechuga de pollo")
        expect(response.body).to include(I18n.t("shopping_lists.show.this_week"))
        expect(response.body).to include(I18n.t("shopping_lists.show.next_week"))
        expect(response.body).to include(CGI.escapeHTML(shopping_list_path(week: "2026-W50", servings: 3)))
      end
    end

    it "allows switching to upcoming week explicitly on Monday and preserves week on servings buttons", :unauthenticated do
      travel_to Date.new(2026, 11, 30) do # Monday of W49
        get shopping_list_path(week: "2026-W50")

        expect(response).to have_http_status(:ok)
        expect(response.body).to include('data-week-key="2026-W50"')
        expect(response.body).to include("Salmón")
        expect(response.body).not_to include("Pechuga de pollo")
        expect(response.body).to include(CGI.escapeHTML(shopping_list_path(week: "2026-W50", servings: 1)))
        expect(response.body).to include(CGI.escapeHTML(shopping_list_path(week: "2026-W50", servings: 3)))
      end
    end

    it "clamps unauthenticated guest requests for past weeks to default_for_planning", :unauthenticated do
      travel_to Date.new(2026, 11, 30) do
        get shopping_list_path(week: "2026-W48")

        expect(response).to have_http_status(:ok)
        expect(response.body).to include('data-week-key="2026-W49"')
        expect(response.body).to include("Pechuga de pollo")
        expect(response.body).not_to include("Atún fresco")
      end
    end

    it "allows authenticated owners to inspect past weeks" do
      travel_to Date.new(2026, 11, 30) do
        get shopping_list_path(week: "2026-W48")

        expect(response).to have_http_status(:ok)
        expect(response.body).to include('data-week-key="2026-W48"')
        expect(response.body).to include("Atún fresco")
      end
    end
  end

  describe "FEAT-19 pantry-aware badges, collapsed in-stock staples, and owner-only restock" do
    let!(:salt) do
      Ingredient.create!(
        name: "Sal",
        supermarket_section: "Despensa",
        pantry_staple: true,
        stock_status: "low",
        stock_updated_at: 1.day.ago
      )
    end

    before do
      chicken.update!(stock_status: "in_stock", stock_quantity: "1 kg", stock_updated_at: 1.day.ago)
      olive_oil.update!(stock_status: "in_stock", stock_updated_at: 2.days.ago)
      DishIngredient.create!(dish: dish, ingredient: salt, suggested_quantity: "5g")
      MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dish) # W50 (future when today is W49)
    end

    it "shows future-week 'En casa hoy' badge, low badge, collapsed in-stock staples, and hides restock button for guests", :unauthenticated do
      travel_to Date.new(2026, 11, 30) do
        expect {
          get shopping_list_path(week: "2026-W50")
        }.not_to change(HouseholdSetting, :count)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(I18n.t("shopping_lists.show.in_home_today_badge", qty: "1 kg"))
        expect(response.body).to include(I18n.t("shopping_lists.show.low_stock_badge"))
        expect(response.body).to include(I18n.t("shopping_lists.show.already_at_home_summary", count: 1))
        expect(response.body).not_to include(I18n.t("pantry.restock.button"))
      end
    end

    it "shows the owner-only restock button for authenticated owners" do
      travel_to Date.new(2026, 11, 30) do
        get shopping_list_path(week: "2026-W50")

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(I18n.t("pantry.restock.button"))
      end
    end

    it "does not show empty list state when a week only has in-stock pantry staples" do
      staple_only_dish = Dish.create!(name: "Solo aceite", categories: [ "Dinner" ])
      DishIngredient.create!(dish: staple_only_dish, ingredient: olive_oil, suggested_quantity: "15ml")
      MealPlan.create!(date: Date.new(2026, 12, 14), dinner_dish: staple_only_dish) # 2026-W51

      travel_to Date.new(2026, 11, 30) do
        get shopping_list_path(week: "2026-W51")

        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include(I18n.t("shopping_lists.show.empty_title"))
        expect(response.body).to include(I18n.t("shopping_lists.show.already_at_home_summary", count: 1))
      end
    end
  end
end
