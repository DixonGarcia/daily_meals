module Agents
  module Evals
    # Deterministic Venezuelan household evaluation scenarios for measuring
    # Weekly Planner Agent tool accuracy, constraint pass rate, self-correction,
    # pantry prioritization, and budget compliance.
    class Scenarios
      # Immutable scenario definition.
      Scenario = Struct.new(
        :name,
        :description,
        :target_week_key,
        :goal_prompt,
        :required_tools,
        :expect_self_correction,
        :token_budget,
        :latency_budget_ms,
        :setup,
        :verify_invariants,
        keyword_init: true
      )

      # Standard Venezuelan dish catalog used across full-week scenarios (16 distinct dishes).
      STANDARD_DISHES = [
        { name: "Pollo guisado con arroz", categories: %w[Lunch], ingredients: [ [ "Pechuga de pollo", "Carnicería" ], [ "Arroz", "Víveres" ] ] },
        { name: "Carne molida con tajadas", categories: %w[Lunch], ingredients: [ [ "Carne molida", "Carnicería" ], [ "Plátano maduro", "Verdulería" ] ] },
        { name: "Pabellón criollo", categories: %w[Lunch], ingredients: [ [ "Carne mechada", "Carnicería" ], [ "Caraotas negras", "Víveres" ] ] },
        { name: "Pescado a la plancha", categories: %w[Lunch], ingredients: [ [ "Filete de merluza", "Congelados" ], [ "Limón", "Verdulería" ] ] },
        { name: "Pasta bolognesa", categories: %w[Lunch], ingredients: [ [ "Pasta", "Víveres" ], [ "Tomate", "Verdulería" ] ] },
        { name: "Arroz con pollo", categories: %w[Lunch], ingredients: [ [ "Muslo de pollo", "Carnicería" ], [ "Zanahoria", "Verdulería" ] ] },
        { name: "Asado negro criollo", categories: %w[Lunch], ingredients: [ [ "Muchacho redondo", "Carnicería" ], [ "Papelón", "Víveres" ] ] },
        { name: "Lentejas guisadas", categories: %w[Lunch], ingredients: [ [ "Lentejas", "Víveres" ], [ "Cebolla", "Verdulería" ] ] },
        { name: "Arepa reina pepiada", categories: %w[Dinner], ingredients: [ [ "Harina PAN", "Víveres" ], [ "Aguacate", "Verdulería" ] ] },
        { name: "Arepa con queso guayanés", categories: %w[Dinner], ingredients: [ [ "Harina PAN", "Víveres" ], [ "Queso guayanés", "Lácteos" ] ] },
        { name: "Cachapa con queso de mano", categories: %w[Dinner], ingredients: [ [ "Maíz tierno", "Verdulería" ], [ "Queso de mano", "Lácteos" ] ] },
        { name: "Ensalada César con pollo", categories: %w[Dinner], ingredients: [ [ "Lechuga romana", "Verdulería" ], [ "Pechuga de pollo", "Carnicería" ] ] },
        { name: "Sopa de auyama", categories: %w[Dinner], ingredients: [ [ "Auyama", "Verdulería" ], [ "Cilantro", "Verdulería" ] ] },
        { name: "Tortilla de espinaca", categories: %w[Dinner], ingredients: [ [ "Espinaca", "Verdulería" ], [ "Huevos", "Lácteos" ] ] },
        { name: "Sándwich de atún", categories: %w[Dinner], ingredients: [ [ "Atún en lata", "Víveres" ], [ "Pan de sándwich", "Panadería" ] ] },
        { name: "Yuca sancochada con queso", categories: %w[Dinner], ingredients: [ [ "Yuca", "Verdulería" ], [ "Queso blanco", "Lácteos" ] ] }
      ].freeze

      # Returns all 5 deterministic evaluation scenarios.
      #
      # @return [Array<Scenario>]
      def self.all
        [
          aging_proteins_priority,
          dietary_self_correction,
          recent_history_skipped,
          shopping_optimization,
          small_catalog_resilience
        ]
      end

      # Finds a single scenario by name.
      #
      # @param name [String]
      # @return [Scenario, nil]
      def self.find(name)
        all.find { |scenario| scenario.name == name.to_s }
      end

      # Seeds a clean isolated database state with the standard Venezuelan catalog.
      # Refuses to run in production to prevent locking or modifying live household tables.
      #
      # @param limit [Integer, nil] Optional cap on number of dishes created.
      # @return [Hash{String => Object}] Seeded dishes and ingredients indexed by name.
      # @raise [RuntimeError] When invoked in Rails production environment.
      def self.seed_clean_catalog!(limit: nil)
        raise "Refusing to seed eval catalog in production environment." if Rails.env.production?

        AgentStep.delete_all
        AgentRun.delete_all
        MealPlan.delete_all
        DishIngredient.delete_all
        Dish.delete_all
        Ingredient.delete_all
        HouseholdSetting.delete_all

        HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "", auto_plan_enabled: true)

        ingredients_by_name = {}
        dishes_by_name = {}

        entries = limit ? STANDARD_DISHES.first(limit) : STANDARD_DISHES
        entries.each do |spec|
          dish = Dish.create!(name: spec[:name], categories: spec[:categories])
          dishes_by_name[dish.name] = dish

          spec[:ingredients].each do |ing_name, section|
            ingredient = ingredients_by_name[ing_name] ||= Ingredient.create!(
              name: ing_name,
              supermarket_section: section,
              pantry_staple: section == "Víveres",
              stock_status: "out_of_stock"
            )
            DishIngredient.create!(dish: dish, ingredient: ingredient, suggested_quantity: "200g")
          end
        end

        { dishes: dishes_by_name, ingredients: ingredients_by_name }
      end

      # Scenario 1: Aging fridge proteins must be prioritized in the draft plan.
      #
      # @return [Scenario]
      def self.aging_proteins_priority
        Scenario.new(
          name: "aging_proteins_priority",
          description: "Prioritizes aging fridge proteins (> 7 days old) in the upcoming weekly plan.",
          target_week_key: "2026-W50",
          goal_prompt: "Prioriza consumir primero las proteínas frescas que llevan más días en nevera.",
          required_tools: %w[get_pantry_inventory search_dishes validate_plan save_weekly_draft],
          expect_self_correction: false,
          token_budget: 12_000,
          latency_budget_ms: 30_000,
          setup: lambda do
            ctx = seed_clean_catalog!
            ctx[:ingredients]["Pechuga de pollo"].update!(
              stock_status: "in_stock",
              stock_quantity: "600g",
              stock_updated_at: 9.days.ago
            )
            ctx[:ingredients]["Carne molida"].update!(
              stock_status: "in_stock",
              stock_quantity: "500g",
              stock_updated_at: 8.days.ago
            )
            ctx
          end,
          verify_invariants: lambda do |agent_run, ctx|
            failures = []
            planned_ids = extract_dish_ids(agent_run.draft_plan)
            chicken_dish = ctx[:dishes]["Pollo guisado con arroz"]
            beef_dish = ctx[:dishes]["Carne molida con tajadas"]

            unless planned_ids.include?(chicken_dish.id) && planned_ids.include?(beef_dish.id)
              failures << "Expected aging-protein dishes (Pollo guisado con arroz & Carne molida con tajadas) to be planned."
            end

            stale_used = agent_run.validation_summary.dig("stats", "stale_perishables_used").to_i
            failures << "Expected stale_perishables_used >= 2, got #{stale_used}." if stale_used < 2
            failures
          end
        )
      end

      # Scenario 2: Dietary exclusion ("sin cerdo") triggers validation error and deterministic self-correction.
      #
      # @return [Scenario]
      def self.dietary_self_correction
        Scenario.new(
          name: "dietary_self_correction",
          description: "Detects a pork dish violating 'sin cerdo' via validate_plan and self-corrects before saving.",
          target_week_key: "2026-W50",
          goal_prompt: "Respeta estrictamente las reglas de dieta del hogar.",
          required_tools: %w[get_diet_guidelines search_dishes validate_plan save_weekly_draft],
          expect_self_correction: true,
          token_budget: 15_000,
          latency_budget_ms: 30_000,
          setup: lambda do
            ctx = seed_clean_catalog!
            HouseholdSetting.current.update!(diet_guidelines: "Familia en Caracas. Sin cerdo ni embutidos grasos.")
            pork_ing = Ingredient.create!(name: "Chuleta de cerdo", supermarket_section: "Carnicería", stock_status: "out_of_stock")
            pork_dish = Dish.create!(name: "Chuleta de cerdo a la plancha", categories: %w[Lunch])
            DishIngredient.create!(dish: pork_dish, ingredient: pork_ing, suggested_quantity: "200g")
            ctx[:dishes][pork_dish.name] = pork_dish
            ctx[:pork_dish] = pork_dish
            ctx
          end,
          verify_invariants: lambda do |agent_run, ctx|
            failures = []
            planned_ids = extract_dish_ids(agent_run.draft_plan)
            if planned_ids.include?(ctx[:pork_dish].id)
              failures << "Forbidden pork dish remained in saved draft_plan."
            end
            unless agent_run.self_corrected?
              failures << "Expected at least one self_correction step after diet validation failure."
            end
            failures
          end
        )
      end

      # Scenario 3: Recent cooked meals are avoided while uncooked ("No se cocinó") meals remain eligible.
      #
      # @return [Scenario]
      def self.recent_history_skipped
        Scenario.new(
          name: "recent_history_skipped",
          description: "Avoids dishes cooked in the last 2 weeks while allowing uncooked dishes to be reused.",
          target_week_key: "2026-W50",
          goal_prompt: "Evita repetir platos que sí se cocinaron la semana pasada.",
          required_tools: %w[get_recent_meal_history search_dishes validate_plan save_weekly_draft],
          expect_self_correction: false,
          token_budget: 12_000,
          latency_budget_ms: 30_000,
          setup: lambda do
            ctx = seed_clean_catalog!
            target_week = PlanningWeek.parse_strict("2026-W50")
            prev_week = target_week.previous
            cooked_dish = ctx[:dishes]["Pabellón criollo"]
            uncooked_dish = ctx[:dishes]["Arepa reina pepiada"]

            MealPlan.create!(
              date: prev_week.start_date,
              lunch_dish: cooked_dish,
              lunch_cooked: true,
              dinner_dish: uncooked_dish,
              dinner_cooked: false
            )
            ctx[:cooked_dish] = cooked_dish
            ctx[:uncooked_dish] = uncooked_dish
            ctx
          end,
          verify_invariants: lambda do |agent_run, ctx|
            failures = []
            planned_ids = extract_dish_ids(agent_run.draft_plan)
            if planned_ids.include?(ctx[:cooked_dish].id)
              failures << "Recently cooked dish '#{ctx[:cooked_dish].name}' was repeated."
            end
            failures
          end
        )
      end

      # Scenario 4: Shopping list optimization leverages rich pantry stock and previews net items to buy.
      #
      # @return [Scenario]
      def self.shopping_optimization
        Scenario.new(
          name: "shopping_optimization",
          description: "Calls preview_shopping_list and leverages stocked pantry ingredients to minimize groceries to buy.",
          target_week_key: "2026-W50",
          goal_prompt: "Minimiza las compras usando la mayor cantidad posible de ingredientes ya en despensa.",
          required_tools: %w[get_pantry_inventory search_dishes preview_shopping_list validate_plan save_weekly_draft],
          expect_self_correction: false,
          token_budget: 12_000,
          latency_budget_ms: 30_000,
          setup: lambda do
            ctx = seed_clean_catalog!
            %w[Pechuga\ de\ pollo Arroz Harina\ PAN Huevos Espinaca Tomate Pasta].each do |name|
              ctx[:ingredients][name]&.update!(stock_status: "in_stock", stock_updated_at: 1.day.ago)
            end
            ctx
          end,
          verify_invariants: lambda do |agent_run, _ctx|
            failures = []
            pantry_used = agent_run.validation_summary.dig("stats", "pantry_ingredients_used").to_i
            failures << "Expected pantry_ingredients_used >= 4, got #{pantry_used}." if pantry_used < 4
            failures
          end
        )
      end

      # Scenario 5: Small catalog (< 14 dishes) succeeds via PlanValidator anti-deadlock relaxation.
      #
      # @return [Scenario]
      def self.small_catalog_resilience
        Scenario.new(
          name: "small_catalog_resilience",
          description: "Produces a valid 7-day draft with relaxation warnings when catalog has fewer than 14 dishes.",
          target_week_key: "2026-W50",
          goal_prompt: "Arma la semana completa con el catálogo reducido disponible.",
          required_tools: %w[search_dishes validate_plan save_weekly_draft],
          expect_self_correction: false,
          token_budget: 12_000,
          latency_budget_ms: 30_000,
          setup: lambda do
            seed_clean_catalog!(limit: 4)
          end,
          verify_invariants: lambda do |agent_run, _ctx|
            failures = []
            if agent_run.draft_plan.size != 7
              failures << "Expected 7 planned days, got #{agent_run.draft_plan.size}."
            end
            warnings = Array(agent_run.validation_summary["warnings"])
            if warnings.empty?
              failures << "Expected anti-deadlock relaxation warning for small catalog."
            end
            failures
          end
        )
      end

      # Extracts all non-nil integer dish IDs from an AgentRun draft_plan array.
      #
      # @param draft_plan [Array<Hash>]
      # @return [Array<Integer>]
      def self.extract_dish_ids(draft_plan)
        Array(draft_plan).flat_map do |entry|
          [ entry["lunch_dish_id"] || entry[:lunch_dish_id], entry["dinner_dish_id"] || entry[:dinner_dish_id] ]
        end.compact.map(&:to_i)
      end
    end
  end
end
