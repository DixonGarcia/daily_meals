require "rails_helper"

RSpec.describe Agents::ToolRegistry do
  let(:target_week) { PlanningWeek.parse_strict("2026-W50") }
  let!(:agent_run) do
    AgentRun.create!(
      trigger: "manual",
      status: "running",
      target_week_key: target_week.key,
      week_start_date: target_week.start_date
    )
  end

  let!(:chicken) do
    Ingredient.create!(
      name: "Pechuga de pollo",
      supermarket_section: "Carnicería",
      stock_status: "in_stock",
      stock_quantity: "600g",
      stock_updated_at: 1.day.ago
    )
  end

  let!(:rice) do
    Ingredient.create!(
      name: "Arroz blanco",
      supermarket_section: "Víveres",
      pantry_staple: true,
      stock_status: "low",
      stock_updated_at: 3.days.ago
    )
  end

  let!(:tomato) do
    Ingredient.create!(
      name: "Tomate perita",
      supermarket_section: "Verdulería",
      stock_status: "out_of_stock"
    )
  end

  let!(:dish_a) do
    d = Dish.create!(name: "Pollo a la plancha", categories: [ "Lunch", "Dinner" ])
    DishIngredient.create!(dish: d, ingredient: chicken, suggested_quantity: "150g")
    DishIngredient.create!(dish: d, ingredient: rice, suggested_quantity: "100g")
    d
  end

  let!(:dish_b) do
    d = Dish.create!(name: "Ensalada de tomate", categories: [ "Dinner" ])
    DishIngredient.create!(dish: d, ingredient: tomato, suggested_quantity: "2 unidades")
    d
  end

  subject(:registry) { described_class.new(agent_run: agent_run) }

  it "declares all 7 domain tools for Gemini functionDeclarations" do
    names = registry.declarations.map { |d| d[:name] }
    expect(names).to contain_exactly(
      "get_pantry_inventory",
      "get_recent_meal_history",
      "get_diet_guidelines",
      "search_dishes",
      "preview_shopping_list",
      "validate_plan",
      "save_weekly_draft"
    )
  end

  it "executes get_pantry_inventory, get_diet_guidelines, get_recent_meal_history, and search_dishes" do
    HouseholdSetting.current.update!(servings_multiplier: 2, diet_guidelines: "Sin azúcar refinada")
    MealPlan.create!(date: target_week.previous.start_date, lunch_dish: dish_a, lunch_cooked: true)

    pantry = registry.execute("get_pantry_inventory", {})
    expect(pantry[:payload][:in_stock].map { |i| i[:name] }).to include("Pechuga de pollo")
    expect(pantry[:payload][:low].map { |i| i[:name] }).to include("Arroz blanco")

    diet = registry.execute("get_diet_guidelines", {})
    expect(diet[:payload][:diet_guidelines]).to eq("Sin azúcar refinada")
    expect(diet[:payload][:servings_multiplier]).to eq(2)

    history = registry.execute("get_recent_meal_history", { "weeks" => 2 })
    expect(history[:payload][:weeks].first[:days].first[:lunch]).to eq("Pollo a la plancha")

    search = registry.execute("search_dishes", { "ingredient" => "pollo" })
    expect(search[:payload][:dishes].map { |d| d[:id] }).to eq([ dish_a.id ])
  end

  it "executes preview_shopping_list without writing to meal_plans" do
    plan = [ { "day" => "Monday", "lunch_dish_id" => dish_a.id, "dinner_dish_id" => dish_b.id } ]

    expect {
      result = registry.execute("preview_shopping_list", { "proposed_plan" => plan })
      expect(result[:status]).to eq("ok")
      expect(result[:payload][:fresh_count]).to eq(2)
      expect(result[:payload][:items_to_buy_count]).to eq(2) # Tomate (out_of_stock) + Arroz (low)
      expect(result[:payload][:already_in_stock_count]).to eq(1) # Pollo (in_stock)
    }.not_to change(MealPlan, :count)
  end

  it "revalidates before saving in save_weekly_draft and persists awaiting_approval without writing meal_plans" do
    # Invalid draft (hallucinated ID) must be rejected
    bad_result = registry.execute("save_weekly_draft", {
      "week" => target_week.key,
      "plan" => [ { "day" => "Monday", "lunch_dish_id" => 999_999, "dinner_dish_id" => dish_b.id } ],
      "rationale" => "Prueba"
    })
    expect(bad_result[:payload][:saved]).to be false
    expect(agent_run.reload.status).to eq("running")

    # Valid draft (small catalog anti-deadlock allows saving)
    valid_plan = MealPlan::DAYS_OF_WEEK.map do |day|
      { "day" => day, "lunch_dish_id" => dish_a.id, "dinner_dish_id" => dish_b.id }
    end

    expect {
      good_result = registry.execute("save_weekly_draft", {
        "week" => target_week.key,
        "plan" => valid_plan,
        "rationale" => "Aprovechamos la pechuga de pollo disponible en casa."
      })
      expect(good_result[:payload][:saved]).to be true
    }.not_to change(MealPlan, :count)

    agent_run.reload
    expect(agent_run.status).to eq("awaiting_approval")
    expect(agent_run.draft_plan.size).to eq(7)
    expect(agent_run.rationale).to include("pechuga de pollo")
  end

  it "rejects save_weekly_draft when week mismatches target_week and handles malformed preview_shopping_list safely" do
    wrong_week = registry.execute("save_weekly_draft", {
      "week" => "2026-W52",
      "plan" => [],
      "rationale" => "Prueba"
    })
    expect(wrong_week[:status]).to eq("warning")
    expect(wrong_week[:payload][:saved]).to be false

    malformed = registry.execute("preview_shopping_list", {
      "proposed_plan" => [ "invalid-entry", { "day" => "Monday", "lunch_dish_id" => dish_a.id } ]
    })
    expect(malformed[:status]).to eq("ok")
    expect(malformed[:payload][:items_to_buy_count]).to eq(1)

    unknown = registry.execute("nonexistent_tool", {})
    expect(unknown[:status]).to eq("error")
    expect(unknown[:summary]).to include("Herramienta no reconocida")
  end

  it "includes active ad_hoc_items (leftovers & prepared fridge items) in get_pantry_inventory" do
    fresh_leftover = PantryItem.create!(
      name: "Sobras de pasta",
      stock_status: "in_stock",
      stock_quantity: "2 porciones",
      notes: "Hecha ayer",
      stock_updated_at: 1.day.ago
    )
    stale_leftover = PantryItem.create!(
      name: "Salsa preparada",
      stock_status: "low",
      stock_quantity: "Media taza",
      stock_updated_at: 8.days.ago
    )
    PantryItem.create!(name: "Sopa terminada", stock_status: "out_of_stock")

    result = registry.execute("get_pantry_inventory", {})
    expect(result[:status]).to eq("ok")

    ad_hoc = result[:payload][:ad_hoc_items]
    expect(ad_hoc.map { |i| i[:id] }).to eq([ stale_leftover.id, fresh_leftover.id ])
    expect(ad_hoc.first[:stale_perishable]).to be(true)
    expect(ad_hoc.last[:notes]).to eq("Hecha ayer")
    expect(result[:summary]).to include("sobras")
  end
end
