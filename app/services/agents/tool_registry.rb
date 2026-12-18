module Agents
  # Registry and executor for the 7 domain tools exposed to the Weekly Planner Agent.
  # Six tools are strictly read-only; the seventh (`save_weekly_draft`) revalidates
  # deterministically via Agents::PlanValidator and persists a draft on AgentRun
  # in `awaiting_approval` status without ever writing to `meal_plans`.
  class ToolRegistry
    # Maximum number of dishes returned by a single search_dishes call.
    MAX_SEARCH_RESULTS = 40

    # Initializes the registry bound to an active AgentRun.
    #
    # @param agent_run [AgentRun]
    def initialize(agent_run:)
      @agent_run = agent_run
      @target_week = agent_run.target_week
    end

    # Returns Gemini v1beta functionDeclarations schemas for all 7 domain tools.
    #
    # @return [Array<Hash>]
    def declarations
      [
        {
          name: "get_pantry_inventory",
          description: "Reads current household fridge and pantry inventory (catalog in_stock, low, aging perishables, and ad_hoc_items leftovers/prepared items).",
          parameters: {
            type: "OBJECT",
            properties: {}
          }
        },
        {
          name: "get_recent_meal_history",
          description: "Reads meal plans from the preceding 1 to 4 ISO weeks, including cooked vs not-cooked flags, to avoid repetition.",
          parameters: {
            type: "OBJECT",
            properties: {
              weeks: {
                type: "INTEGER",
                description: "Number of preceding weeks to inspect (1..4, default 2)."
              }
            }
          }
        },
        {
          name: "get_diet_guidelines",
          description: "Reads the household servings multiplier and Spanish dietary guidelines.",
          parameters: {
            type: "OBJECT",
            properties: {}
          }
        },
        {
          name: "search_dishes",
          description: "Searches the real Dish catalog (with ingredients and stock statuses). Always use real IDs returned by this tool.",
          parameters: {
            type: "OBJECT",
            properties: {
              category: {
                type: "STRING",
                description: "Optional category filter: Breakfast, Lunch, Dinner, Snack, or Other."
              },
              ingredient: {
                type: "STRING",
                description: "Optional Spanish ingredient name substring to find dishes using that ingredient."
              },
              query: {
                type: "STRING",
                description: "Optional dish name substring filter."
              }
            }
          }
        },
        {
          name: "preview_shopping_list",
          description: "Computes the net shopping list for a proposed weekly plan without modifying the database, separating items to buy from items already in stock.",
          parameters: {
            type: "OBJECT",
            properties: {
              proposed_plan: {
                type: "ARRAY",
                description: "Array of daily entries with day (Monday..Sunday), lunch_dish_id, and dinner_dish_id.",
                items: {
                  type: "OBJECT",
                  properties: {
                    day: { type: "STRING" },
                    lunch_dish_id: { type: "INTEGER", nullable: true },
                    dinner_dish_id: { type: "INTEGER", nullable: true }
                  },
                  required: %w[day]
                }
              }
            },
            required: %w[proposed_plan]
          }
        },
        {
          name: "validate_plan",
          description: "Runs deterministic validation on a proposed weekly plan (coverage, real IDs, recent cooked repeats, diet exclusions, defrost alerts, pantry usage).",
          parameters: {
            type: "OBJECT",
            properties: {
              proposed_plan: {
                type: "ARRAY",
                description: "Array of daily entries with day (Monday..Sunday), lunch_dish_id, and dinner_dish_id.",
                items: {
                  type: "OBJECT",
                  properties: {
                    day: { type: "STRING" },
                    lunch_dish_id: { type: "INTEGER", nullable: true },
                    dinner_dish_id: { type: "INTEGER", nullable: true }
                  },
                  required: %w[day]
                }
              }
            },
            required: %w[proposed_plan]
          }
        },
        {
          name: "save_weekly_draft",
          description: "Revalidates and persists the final weekly draft in awaiting_approval status with a concise Spanish rationale. Never writes directly to meal_plans.",
          parameters: {
            type: "OBJECT",
            properties: {
              week: {
                type: "STRING",
                description: "Target ISO week key (e.g. 2026-W50)."
              },
              plan: {
                type: "ARRAY",
                description: "Final validated daily entries with day, lunch_dish_id, and dinner_dish_id.",
                items: {
                  type: "OBJECT",
                  properties: {
                    day: { type: "STRING" },
                    lunch_dish_id: { type: "INTEGER", nullable: true },
                    dinner_dish_id: { type: "INTEGER", nullable: true }
                  },
                  required: %w[day]
                }
              },
              rationale: {
                type: "STRING",
                description: "Concise Spanish rationale (2-4 sentences) explaining pantry reuse, variety, and defrost tips."
              }
            },
            required: %w[week plan rationale]
          }
        }
      ]
    end

    # Dispatches a tool call by name and returns a standardized execution result hash.
    #
    # @param tool_name [String]
    # @param args [Hash]
    # @return [Hash] `{ status: "ok"|"warning"|"error", summary: String, payload: Hash }`
    def execute(tool_name, args)
      safe_args = args.is_a?(Hash) ? args.stringify_keys : {}

      case tool_name.to_s
      when "get_pantry_inventory"
        tool_get_pantry_inventory
      when "get_recent_meal_history"
        tool_get_recent_meal_history(safe_args)
      when "get_diet_guidelines"
        tool_get_diet_guidelines
      when "search_dishes"
        tool_search_dishes(safe_args)
      when "preview_shopping_list"
        tool_preview_shopping_list(safe_args)
      when "validate_plan"
        tool_validate_plan(safe_args)
      when "save_weekly_draft"
        tool_save_weekly_draft(safe_args)
      else
        {
          status: "error",
          summary: I18n.t("agent_runs.tool_summaries.unknown_tool", tool: tool_name.to_s),
          payload: { error: "Unknown tool: #{tool_name}" }
        }
      end
    end

    private

    # Reads active pantry ingredients and ad-hoc fridge leftovers grouped by status and freshness.
    #
    # @return [Hash]
    def tool_get_pantry_inventory
      items = Ingredient.in_pantry.order(:supermarket_section, :name).to_a
      serialized = items.map do |ing|
        {
          id: ing.id,
          name: ing.name,
          supermarket_section: ing.supermarket_section,
          pantry_staple: ing.pantry_staple?,
          stock_status: ing.stock_status,
          stock_quantity: ing.stock_quantity,
          age_days: ing.stock_age_days,
          stale_perishable: ing.stale_perishable?
        }
      end

      ad_hoc_items = PantryItem.in_pantry.ordered_for_pantry.map do |item|
        {
          id: item.id,
          name: item.name,
          stock_status: item.stock_status,
          stock_quantity: item.stock_quantity,
          notes: item.notes,
          age_days: item.stock_age_days,
          stale_perishable: item.stale_perishable?
        }
      end

      in_stock = serialized.select { |i| i[:stock_status] == "in_stock" }
      low = serialized.select { |i| i[:stock_status] == "low" }
      stale = serialized.select { |i| i[:stale_perishable] }
      stale_count = stale.size + ad_hoc_items.count { |i| i[:stale_perishable] }

      summary = if ad_hoc_items.any?
                  I18n.t(
                    "agent_runs.tool_summaries.pantry_inventory_with_ad_hoc",
                    in_stock: in_stock.size,
                    low: low.size,
                    ad_hoc: ad_hoc_items.size,
                    stale: stale_count
                  )
      else
                  I18n.t(
                    "agent_runs.tool_summaries.pantry_inventory",
                    in_stock: in_stock.size,
                    low: low.size,
                    stale: stale_count
                  )
      end

      {
        status: "ok",
        summary: summary,
        payload: {
          in_stock: in_stock,
          low: low,
          stale_perishables: stale,
          ad_hoc_items: ad_hoc_items
        }
      }
    end

    # Reads preceding weeks of meal history including cooked/not-cooked flags.
    #
    # @param args [Hash]
    # @return [Hash]
    def tool_get_recent_meal_history(args)
      weeks_count = (args["weeks"].presence || 2).to_i.clamp(1, 4)
      weeks = MealPlan.recent_weeks_summary(before: @target_week, count: weeks_count)
      total_days = weeks.sum { |w| w[:days].size }

      {
        status: "ok",
        summary: I18n.t(
          "agent_runs.tool_summaries.recent_meal_history",
          weeks: weeks.size,
          days: total_days
        ),
        payload: {
          target_week: @target_week.key,
          weeks_checked: weeks_count,
          weeks: weeks
        }
      }
    end

    # Reads HouseholdSetting diet guidelines and servings multiplier without DB writes.
    #
    # @return [Hash]
    def tool_get_diet_guidelines
      setting = HouseholdSetting.current_or_default
      summary_key = setting.guidelines_present? ? "diet_guidelines_active" : "diet_guidelines_empty"
      summary = I18n.t("agent_runs.tool_summaries.#{summary_key}", servings: setting.servings_multiplier)

      {
        status: "ok",
        summary: summary,
        payload: {
          servings_multiplier: setting.servings_multiplier,
          diet_guidelines: setting.diet_guidelines.to_s
        }
      }
    end

    # Searches real Dish records with their ingredients and pantry stock status.
    #
    # @param args [Hash]
    # @return [Hash]
    def tool_search_dishes(args)
      scope = Dish.includes(dish_ingredients: :ingredient).order(:name)

      category = args["category"].to_s.strip
      scope = scope.for_category(category) if Dish::CATEGORIES.include?(category)

      dishes = scope.to_a
      allergen_guard = AllergenGuard.new
      dishes = allergen_guard.filter_dishes(dishes) if allergen_guard.allergens?

      query = args["query"].to_s.strip.downcase
      if query.present?
        dishes = dishes.select { |d| d.name.downcase.include?(query) }
      end

      ingredient_query = args["ingredient"].to_s.strip.downcase
      if ingredient_query.present?
        dishes = dishes.select do |d|
          d.dish_ingredients.any? { |di| di.ingredient&.name.to_s.downcase.include?(ingredient_query) }
        end
      end

      limited = dishes.first(MAX_SEARCH_RESULTS)
      serialized = limited.map do |dish|
        {
          id: dish.id,
          name: dish.name,
          categories: dish.effective_categories,
          ingredients: dish.dish_ingredients.filter_map do |di|
            ing = di.ingredient
            next unless ing

            {
              name: ing.name,
              section: ing.supermarket_section,
              stock_status: ing.stock_status,
              stale_perishable: ing.stale_perishable?
            }
          end
        }
      end

      {
        status: "ok",
        summary: I18n.t("agent_runs.tool_summaries.search_dishes", count: serialized.size),
        payload: {
          total_matching: dishes.size,
          dishes: serialized
        }
      }
    end

    # Previews the net shopping list for a proposed plan using in-memory MealPlan objects.
    #
    # @param args [Hash]
    # @return [Hash]
    def tool_preview_shopping_list(args)
      raw_plan = Array(args["proposed_plan"])
      preview = build_shopping_preview(raw_plan)

      {
        status: "ok",
        summary: I18n.t(
          "agent_runs.tool_summaries.preview_shopping_list",
          to_buy: preview[:items_to_buy_count],
          in_stock: preview[:already_in_stock_count]
        ),
        payload: preview
      }
    end

    # Runs deterministic PlanValidator against proposed_plan.
    #
    # @param args [Hash]
    # @return [Hash]
    def tool_validate_plan(args)
      result = PlanValidator.new(
        target_week: @target_week,
        parameters: @agent_run.effective_parameters
      ).validate(args["proposed_plan"])

      status = result[:valid] ? "ok" : "warning"
      summary = if result[:valid]
                  I18n.t(
                    "agent_runs.tool_summaries.validate_plan_valid",
                    slots: result[:stats][:planned_slots],
                    pantry: result[:stats][:pantry_ingredients_used]
                  )
      else
                  I18n.t("agent_runs.tool_summaries.validate_plan_invalid", count: result[:errors].size)
      end

      {
        status: status,
        summary: summary,
        payload: result
      }
    end

    # Revalidates and persists the proposed weekly draft onto AgentRun in awaiting_approval status.
    # Never writes to meal_plans.
    #
    # @param args [Hash]
    # @return [Hash]
    def tool_save_weekly_draft(args)
      requested_week = args["week"].to_s.strip
      if requested_week.present? && requested_week != @target_week.key
        return {
          status: "warning",
          summary: I18n.t("agent_runs.tool_summaries.save_draft_wrong_week", expected: @target_week.key),
          payload: {
            saved: false,
            errors: [ "Target week mismatch: expected #{@target_week.key}, got #{requested_week}." ],
            warnings: []
          }
        }
      end

      raw_plan = Array(args["plan"])
      rationale = args["rationale"].to_s.strip.truncate(2000)

      validation = PlanValidator.new(
        target_week: @target_week,
        parameters: @agent_run.effective_parameters
      ).validate(raw_plan)

      unless validation[:valid]
        return {
          status: "warning",
          summary: I18n.t("agent_runs.tool_summaries.save_draft_rejected", count: validation[:errors].size),
          payload: {
            saved: false,
            errors: validation[:errors],
            warnings: validation[:warnings]
          }
        }
      end

      normalized_plan = normalize_draft_plan(raw_plan)
      shopping_preview = build_shopping_preview(normalized_plan)

      @agent_run.update!(
        status: "awaiting_approval",
        draft_plan: normalized_plan,
        rationale: rationale.presence || I18n.t("agent_runs.default_rationale"),
        validation_summary: validation,
        shopping_preview: shopping_preview
      )

      {
        status: "ok",
        summary: I18n.t(
          "agent_runs.tool_summaries.save_draft_saved",
          week: @target_week.key,
          slots: validation[:stats][:planned_slots]
        ),
        payload: {
          saved: true,
          target_week: @target_week.key,
          planned_slots: validation[:stats][:planned_slots],
          warnings: validation[:warnings]
        }
      }
    end

    # Builds virtual in-memory MealPlan objects and invokes ShoppingListGenerator without DB writes.
    #
    # @param raw_plan [Array<Hash>]
    # @return [Hash]
    def build_shopping_preview(raw_plan)
      normalized_entries = normalize_draft_plan(raw_plan)
      dish_ids = normalized_entries.flat_map { |item| [ item["lunch_dish_id"], item["dinner_dish_id"] ] }.compact.uniq
      dishes_by_id = Dish.includes(dish_ingredients: :ingredient).where(id: dish_ids).index_by(&:id)

      virtual_plans = normalized_entries.filter_map do |item|
        date = @target_week.date_for_weekday(item["day"])
        next unless date

        plan = MealPlan.new(date: date, lunch_cooked: true, dinner_cooked: true)
        plan.lunch_dish = dishes_by_id[item["lunch_dish_id"]] if item["lunch_dish_id"]
        plan.dinner_dish = dishes_by_id[item["dinner_dish_id"]] if item["dinner_dish_id"]
        plan
      end

      servings = HouseholdSetting.current_or_default.servings_multiplier
      grouped = ShoppingListGenerator.new(servings: servings, meal_plans: virtual_plans).generate_grouped

      fresh_items = grouped[:fresh].values.flatten
      fresh_in_stock = fresh_items.select { |i| i[:stock_status] == "in_stock" }
      fresh_to_buy = fresh_items.reject { |i| i[:stock_status] == "in_stock" }
      pantry_to_buy = grouped[:pantry].values.flatten
      pantry_in_stock = grouped[:pantry_in_stock].values.flatten

      {
        servings: servings,
        fresh_count: grouped[:fresh_count],
        pantry_count: grouped[:pantry_count],
        pantry_in_stock_count: grouped[:pantry_in_stock_count],
        items_to_buy_count: fresh_to_buy.size + pantry_to_buy.size,
        already_in_stock_count: fresh_in_stock.size + pantry_in_stock.size,
        items_to_buy: (fresh_to_buy + pantry_to_buy).map { |i| { name: i[:ingredient].name, quantity: i[:quantity], section: i[:ingredient].supermarket_section } }.first(30),
        reused_from_pantry: (fresh_in_stock + pantry_in_stock).map { |i| i[:ingredient].name }.uniq.sort
      }
    end

    # Normalizes validated draft plan entries into canonical scoped weekday order with ISO dates,
    # filtering out disabled meal slots and out-of-scope days.
    #
    # @param raw_plan [Array<Hash>]
    # @return [Array<Hash>]
    def normalize_draft_plan(raw_plan)
      params = @agent_run.effective_parameters
      allowed_days = params["days_scope"].to_s == "weekdays" ? MealPlan::DAYS_OF_WEEK.first(5) : MealPlan::DAYS_OF_WEEK
      bool = ActiveModel::Type::Boolean.new
      include_lunch = bool.cast(params["include_lunch"]) != false
      include_dinner = bool.cast(params["include_dinner"]) != false

      by_day = Array(raw_plan).each_with_object({}) do |item, hash|
        next unless item.is_a?(Hash)

        day = (item["day"] || item[:day]).to_s.strip
        next unless allowed_days.include?(day)

        hash[day] = {
          "day" => day,
          "date" => @target_week.date_for_weekday(day).iso8601,
          "lunch_dish_id" => include_lunch ? parse_optional_id(item["lunch_dish_id"] || item[:lunch_dish_id]) : nil,
          "dinner_dish_id" => include_dinner ? parse_optional_id(item["dinner_dish_id"] || item[:dinner_dish_id]) : nil
        }
      end

      allowed_days.filter_map { |day| by_day[day] }
    end

    # Parses an optional positive integer dish ID.
    #
    # @param value [Object]
    # @return [Integer, nil]
    def parse_optional_id(value)
      return nil if value.blank?

      id = value.to_i
      id.positive? ? id : nil
    end
  end
end
