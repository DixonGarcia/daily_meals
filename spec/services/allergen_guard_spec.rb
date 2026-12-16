require "rails_helper"

RSpec.describe AllergenGuard do
  describe "#allergens" do
    it "extracts normalized allergen terms from Alergia lines in diet_guidelines" do
      guidelines = <<~TEXT
        Plan 2172 kcal Venezuela
        Alergia: camarón, maní
        No nos gusta: pollo con huesos
        Alergias: al melocotón
        Preparación: el pescado solo al horno
      TEXT

      guard = described_class.new(diet_guidelines: guidelines)
      expect(guard.allergens).to contain_exactly("camarón", "maní", "melocotón")
      expect(guard.allergens?).to be(true)
    end

    it "splits conjunction-separated allergies ('y' / 'e') into independent terms" do
      guard = described_class.new(diet_guidelines: "Alergia: al camarón y al maní\nAlergias: nueces e higos")
      expect(guard.allergens).to contain_exactly("camarón", "maní", "nueces", "higos")
      expect(guard.violates_new_dish?("name" => "Pasta con camarones", "ingredients" => [])).to be(true)
      expect(guard.violates_new_dish?("name" => "Salsa de maní", "ingredients" => [])).to be(true)
      expect(guard.violates_new_dish?("name" => "Ensalada de higos", "ingredients" => [])).to be(true)
    end

    it "returns empty array when no Alergia lines are present" do
      guard = described_class.new(diet_guidelines: "No nos gusta: brócoli\nPreparación: sin frituras")
      expect(guard.allergens).to eq([])
      expect(guard.allergens?).to be(false)
    end
  end

  describe "#violates_dish? and #violates_new_dish?" do
    let!(:shrimp_ing) { Ingredient.create!(name: "Camarones frescos", supermarket_section: "Carnicería") }
    let!(:rice_ing) { Ingredient.create!(name: "Arroz blanco", supermarket_section: "Víveres") }
    let!(:chicken_ing) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería") }

    let!(:paella) do
      dish = Dish.create!(name: "Arroz marinero", category: "Lunch")
      DishIngredient.create!(dish: dish, ingredient: shrimp_ing, suggested_quantity: "150g")
      DishIngredient.create!(dish: dish, ingredient: rice_ing, suggested_quantity: "100g")
      dish
    end

    let!(:chicken_rice) do
      dish = Dish.create!(name: "Arroz con pollo", category: "Lunch")
      DishIngredient.create!(dish: dish, ingredient: chicken_ing, suggested_quantity: "150g")
      DishIngredient.create!(dish: dish, ingredient: rice_ing, suggested_quantity: "100g")
      dish
    end

    let(:guard) { described_class.new(diet_guidelines: "Alergia: camarón") }

    it "detects allergen in catalog dish ingredients accent-insensitively and across Spanish plurals" do
      expect(guard.violates_dish?(paella)).to be(true)
      expect(guard.violates_dish?(chicken_rice)).to be(false)
    end

    it "detects allergen in proposed new dish name or ingredients" do
      new_shrimp_dish = {
        "name" => "Pasta al ajillo",
        "ingredients" => [
          { "name" => "Camarón pelado", "supermarket_section" => "Carnicería", "suggested_quantity" => "120g" }
        ]
      }
      safe_new_dish = {
        "name" => "Pasta al ajillo",
        "ingredients" => [
          { "name" => "Ajo", "supermarket_section" => "Verdulería", "suggested_quantity" => "2 dientes" }
        ]
      }

      expect(guard.violates_new_dish?(new_shrimp_dish)).to be(true)
      expect(guard.violates_new_dish?(safe_new_dish)).to be(false)
    end

    it "matches Spanish singular/plural endings including -res, -les, -anes, and -e+s nouns without false positives" do
      squid_guard = described_class.new(diet_guidelines: "Alergia: calamar, frijol, pan, tomate")
      expect(squid_guard.violates_new_dish?("name" => "Aros de calamares", "ingredients" => [])).to be(true)
      expect(squid_guard.violates_new_dish?("name" => "Sopa de frijoles negros", "ingredients" => [])).to be(true)
      expect(squid_guard.violates_new_dish?("name" => "Panes artesanales", "ingredients" => [])).to be(true)
      expect(squid_guard.violates_new_dish?("name" => "Salsa de tomates", "ingredients" => [])).to be(true)
      expect(squid_guard.violates_new_dish?("name" => "Empanada de pollo", "ingredients" => [])).to be(false)
    end

    it "does not produce false positives on unrelated words containing a short substring" do
      peanut_guard = described_class.new(diet_guidelines: "Alergia: maní")
      safe_dish = { "name" => "Torta de manzana con manjar", "ingredients" => [ { "name" => "Manzana" } ] }
      unsafe_dish = { "name" => "Pollo en salsa de maní", "ingredients" => [ { "name" => "Maní tostado" } ] }

      expect(peanut_guard.violates_new_dish?(safe_dish)).to be(false)
      expect(peanut_guard.violates_new_dish?(unsafe_dish)).to be(true)
    end
  end

  describe "#filter_proposed_turn" do
    let!(:shrimp_ing) { Ingredient.create!(name: "Camarón", supermarket_section: "Carnicería") }
    let!(:shrimp_dish) do
      d = Dish.create!(name: "Ceviche de camarón", category: "Lunch")
      DishIngredient.create!(dish: d, ingredient: shrimp_ing, suggested_quantity: "150g")
      d
    end
    let!(:safe_dish) { Dish.create!(name: "Pollo a la plancha", category: "Dinner") }
    let(:guard) { described_class.new(diet_guidelines: "Alergia: camarón") }

    it "strips allergen-containing catalog dishes, new dishes, and referencing slots while preserving safe slots and exceptions" do
      changes = [
        { "change_id" => "chg-2026-12-15-lunch", "date" => "2026-12-15", "slot" => "lunch", "entry_type" => "dish", "dish_id" => shrimp_dish.id, "dish_name" => shrimp_dish.name },
        { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner", "entry_type" => "dish", "dish_id" => safe_dish.id, "dish_name" => safe_dish.name },
        { "change_id" => "chg-2026-12-16-lunch", "date" => "2026-12-16", "slot" => "lunch", "entry_type" => "dish", "dish_id" => nil, "new_dish_name" => "Tacos de camarones", "dish_name" => "Tacos de camarones" },
        { "change_id" => "chg-2026-12-16-dinner", "date" => "2026-12-16", "slot" => "dinner", "entry_type" => "exception", "exception_kind" => "eating_out", "exception_label" => "Fuera de casa" }
      ]
      new_dishes = [
        { "name" => "Tacos de camarones", "categories" => [ "Lunch" ], "ingredients" => [ { "name" => "Camarones", "supermarket_section" => "Carnicería", "suggested_quantity" => "150g" } ] },
        { "name" => "Ensalada fresca", "categories" => [ "Dinner" ], "ingredients" => [ { "name" => "Lechuga", "supermarket_section" => "Verdulería", "suggested_quantity" => "80g" } ] }
      ]

      result = guard.filter_proposed_turn(proposed_changes: changes, new_dishes: new_dishes)

      expect(result[:proposed_changes].map { |c| c["change_id"] }).to eq([ "chg-2026-12-15-dinner", "chg-2026-12-16-dinner" ])
      expect(result[:new_dishes].map { |d| d["name"] }).to eq([ "Ensalada fresca" ])
      expect(result[:blocked_dishes]).to contain_exactly("Ceviche de camarón", "Tacos de camarones")
      expect(result[:blocked_allergens]).to eq([ "camarón" ])
    end
  end

  describe "integration with Agents::PlanValidator" do
    it "rejects weekly agent plans containing a dish with a saved Alergia allergen" do
      HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón")
      shrimp = Ingredient.create!(name: "Camarones", supermarket_section: "Carnicería")
      shrimp_dish = Dish.create!(name: "Pasta marinera", category: "Lunch")
      DishIngredient.create!(dish: shrimp_dish, ingredient: shrimp, suggested_quantity: "120g")

      target_week = PlanningWeek.current
      validator = Agents::PlanValidator.new(
        target_week: target_week,
        parameters: { "days_scope" => "weekdays", "include_lunch" => true, "include_dinner" => false, "avoid_repetition" => false }
      )
      plan = MealPlan::DAYS_OF_WEEK.first(5).map { |day| { day: day, lunch_dish_id: shrimp_dish.id, dinner_dish_id: nil } }

      result = validator.validate(plan)
      expect(result[:valid]).to be(false)
      expect(result[:errors].join(" ")).to include("Pasta marinera")
      expect(result[:errors].join(" ").downcase).to include("allergen")
    end
  end

  describe "integration with AiCopilotService and Agents::ToolRegistry" do
    let!(:shrimp_ing) { Ingredient.create!(name: "Camarones frescos", supermarket_section: "Carnicería") }
    let!(:chicken_ing) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería") }
    let!(:hidden_shrimp_dish) do
      d = Dish.create!(name: "Arroz marinero", category: "Lunch")
      DishIngredient.create!(dish: d, ingredient: shrimp_ing, suggested_quantity: "150g")
      d
    end
    let!(:safe_chicken_dish) do
      d = Dish.create!(name: "Arroz con pollo", category: "Lunch")
      DishIngredient.create!(dish: d, ingredient: chicken_ing, suggested_quantity: "150g")
      d
    end

    before do
      HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón")
    end

    it "excludes allergen-containing catalog dishes from AiCopilotService DISH_CATALOG prompt" do
      captured_prompt = nil
      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_intent_response) do |system_instruction:, **_kwargs|
        captured_prompt = system_instruction
        {
          intent: "ask_today",
          proposal_action: "keep_unchanged",
          reply: "Te sugiero Arroz con pollo.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [],
          new_dishes: [],
          rules: [],
          profile_suggestions: []
        }
      end

      session = AiChatSession.create!(title: "Chat Alergia", mode: "menu")
      AiCopilotService.new(gemini_client: fake_client).converse!(session: session, user_message: "¿Qué cocino hoy?")

      expect(captured_prompt).to include("Arroz con pollo")
      expect(captured_prompt).not_to include("Arroz marinero")
    end

    it "excludes allergen-containing catalog dishes from Agents::ToolRegistry search_dishes" do
      target_week = PlanningWeek.current
      run = AgentRun.create!(
        trigger: "manual",
        status: "running",
        target_week_key: target_week.key,
        week_start_date: target_week.start_date
      )
      registry = Agents::ToolRegistry.new(agent_run: run)
      result = registry.execute("search_dishes", {})

      dish_names = result.dig(:payload, :dishes).map { |d| d[:name] }
      expect(dish_names).to include("Arroz con pollo")
      expect(dish_names).not_to include("Arroz marinero")
    end
  end
end
