# Service to handle conversational AI Copilot planning with Gemini, on-the-fly dish and ingredient creation,
# dish ingredient autocomplete, and JSON import/export.
class AiCopilotService
  CATEGORY_MAP = {
    "breakfast" => "Breakfast",
    "desayuno" => "Breakfast",
    "lunch" => "Lunch",
    "almuerzo" => "Lunch",
    "dinner" => "Dinner",
    "cena" => "Dinner",
    "snack" => "Snack",
    "merienda" => "Snack",
    "other" => "Other",
    "otro" => "Other"
  }.freeze

  # Initializes the service with an optional GeminiClient dependency.
  #
  # @param gemini_client [GeminiClient, nil]
  def initialize(gemini_client: nil)
    @gemini_client = gemini_client
  end

  # Exports the catalog of dishes alongside the user's restrictions.
  #
  # @param restrictions [String, nil] The restrictions textual input from the user.
  # @return [Hash] The catalog hash with :dish_catalog and :restrictions.
  def export_catalog(restrictions)
    dishes = Dish.order(:name).map do |dish|
      {
        id: dish.id,
        name: dish.name,
        category: dish.category,
        categories: dish.effective_categories
      }
    end

    {
      dish_catalog: dishes,
      restrictions: restrictions
    }
  end

  # Imports a full meal plan from a JSON payload or parsed Hash structure.
  # Operates inside a transaction to guarantee atomicity.
  #
  # @param payload [String, Hash] The JSON payload or hash describing the planned days and dishes.
  # @return [Boolean] true if the entire import was successful, false otherwise.
  def import_plan(payload)
    data = payload.is_a?(String) ? JSON.parse(payload, symbolize_names: true) : payload
    data = data.with_indifferent_access if data.respond_to?(:with_indifferent_access)

    MealPlan.import_schedule!(data[:meal_plan])
  rescue StandardError
    false
  end

  # Conducts a conversational turn with Gemini, persisting both the user message and the
  # assistant reply alongside any sanitized weekly menu proposal and proposed new dishes.
  #
  # @param session [AiChatSession] The active chat session.
  # @param user_message [String] Natural language prompt from the owner.
  # @param parameters [Hash] Planning parameters selected in the UI.
  # @param target_week [String, nil] Optional ISO week key (e.g. "2026-W50") validated strictly.
  # @return [AiChatMessage] The persisted assistant message.
  def converse!(session:, user_message:, parameters: {}, target_week: nil)
    ensure_latest_schema_cache!
    merged_params = session.effective_parameters.merge(parameters.to_h.stringify_keys)
    cleaned_message = user_message.to_s.strip
    parsed_target_week = PlanningWeek.parse_strict(target_week)
    resolved_target_week = parsed_target_week || session.target_week

    no_calendar = calendar_disabled?(merged_params)

    history = session.ai_chat_messages.map do |msg|
      { role: msg.role, content: msg.content }
    end
    history << { role: "user", content: cleaned_message }

    response = client.generate_plan_response(
      system_instruction: build_system_instruction(merged_params, target_week: resolved_target_week),
      messages: history
    )

    sanitized_dishes = sanitize_proposed_dishes(response[:new_dishes])
    sanitized_plan = no_calendar ? [] : sanitize_proposed_plan(response[:meal_plan])

    assistant_message = nil
    ActiveRecord::Base.transaction do
      session_attrs = { parameters: merged_params }
      session_attrs[:week_start_date] = resolved_target_week.start_date if parsed_target_week || session.week_start_date.nil?
      session.update!(session_attrs)

      session.ai_chat_messages.create!(
        role: "user",
        content: cleaned_message
      )

      assistant_message = session.ai_chat_messages.create!(
        role: "assistant",
        content: response[:reply].presence || "He actualizado la propuesta.",
        proposed_plan: sanitized_plan,
        proposed_dishes: sanitized_dishes
      )

      session.update!(
        status: "active",
        proposed_plan: sanitized_plan,
        proposed_dishes: sanitized_dishes
      )
    end

    assistant_message
  end

  # Atomically creates any included proposed_dishes (and their checked ingredients with overridden quantities),
  # selectively applies resolved MealPlan slots without overwriting untouched slots, and clears the session preview.
  #
  # @param session [AiChatSession]
  # @param dish_overrides [Hash, ActionController::Parameters, nil] Optional user overrides for checkboxes and quantities.
  # @return [Boolean] true if applied successfully.
  def apply_session_plan!(session, dish_overrides: nil)
    ensure_latest_schema_cache!
    return false if session.proposed_plan.blank? && session.proposed_dishes.blank?

    params = session.effective_parameters
    allow_lunch = cast_bool(params["include_lunch"])
    allow_dinner = cast_bool(params["include_dinner"])

    applied = false
    ActiveRecord::Base.transaction do
      created_dishes_by_name = persist_proposed_dishes!(session.proposed_dishes, dish_overrides)

      if session.proposed_plan.present? && !calendar_disabled?(params)
        resolved_plan = resolve_plan_dish_ids(session.proposed_plan, created_dishes_by_name)
        apply_selective_meal_plan!(
          resolved_plan,
          allow_lunch: allow_lunch,
          allow_dinner: allow_dinner,
          week: session.target_week
        )
      end

      session.update!(status: "applied", proposed_plan: [], proposed_dishes: [])
      applied = true
    end
    applied
  rescue ActiveRecord::RecordInvalid
    false
  end

  # Suggests normalized dish categories and ingredient list for a dish name using Gemini,
  # matching existing ingredients case-insensitively.
  #
  # @param dish_name [String]
  # @return [Hash] Hash with :category, :categories, and :ingredients.
  def suggest_ingredients_for_dish(dish_name)
    existing_ingredients = Ingredient.order(:name).to_a
    existing_by_downcase = existing_ingredients.index_by { |i| i.name.downcase.strip }

    raw = client.suggest_dish_ingredients(
      dish_name: dish_name.to_s.strip,
      existing_ingredients: existing_ingredients.map { |i| { name: i.name, supermarket_section: i.supermarket_section } },
      diet_guidelines: HouseholdSetting.current.diet_guidelines.presence
    )

    normalized_categories = normalize_categories(raw[:categories] || raw[:category])
    ingredients = Array(raw[:ingredients]).filter_map do |item|
      next unless item.is_a?(Hash)

      raw_name = (item["name"] || item[:name]).to_s.strip
      next if raw_name.blank?

      matched = existing_by_downcase[raw_name.downcase]
      section = matched ? matched.supermarket_section : normalize_section(item["supermarket_section"] || item[:supermarket_section])
      qty = (item["suggested_quantity"] || item[:suggested_quantity]).to_s.strip.presence || "1 unidad"

      {
        ingredient_id: matched&.id,
        name: matched ? matched.name : raw_name,
        supermarket_section: section,
        suggested_quantity: qty,
        is_new: matched.nil?
      }
    end

    {
      category: normalized_categories.first,
      categories: normalized_categories,
      ingredients: ingredients
    }
  end

  private

  # Refreshes ActiveRecord column cache if a migration added new columns while the dev server was running.
  #
  # @return [void]
  def ensure_latest_schema_cache!
    unless AiChatSession.column_names.include?("proposed_dishes") && AiChatSession.column_names.include?("week_start_date")
      AiChatSession.connection.schema_cache.clear!
      AiChatSession.reset_column_information
    end
    unless AiChatMessage.column_names.include?("proposed_dishes")
      AiChatMessage.connection.schema_cache.clear!
      AiChatMessage.reset_column_information
    end
    unless Dish.column_names.include?("categories")
      Dish.connection.schema_cache.clear!
      Dish.reset_column_information
    end
  end

  # Lazily instantiates the GeminiClient.
  #
  # @return [GeminiClient]
  def client
    @gemini_client ||= GeminiClient.new
  end

  # Returns true when calendar planning is disabled (either days_scope == "none" or both slots unchecked).
  #
  # @param params [Hash]
  # @return [Boolean]
  def calendar_disabled?(params)
    return true if params["days_scope"].to_s == "none"

    !cast_bool(params["include_lunch"]) && !cast_bool(params["include_dinner"])
  end

  # Casts form/JSON boolean values cleanly.
  #
  # @param value [Object]
  # @return [Boolean]
  def cast_bool(value)
    ActiveModel::Type::Boolean.new.cast(value)
  end

  # Constructs the system prompt with the current Dish catalog, Ingredient catalog,
  # target week's MealPlan, recent weeks history, and planning parameters.
  #
  # @param params [Hash]
  # @param target_week [PlanningWeek]
  # @return [String]
  def build_system_instruction(params, target_week: PlanningWeek.default_for_planning)
    catalog = Dish.order(:name).map do |d|
      { id: d.id, name: d.name, categories: d.effective_categories }
    end
    ingredients = Ingredient.order(:name).map { |i| { name: i.name, supermarket_section: i.supermarket_section } }
    current_schedule = MealPlan.in_week(target_week).map do |mp|
      { day: mp.day_of_week, lunch_dish_id: mp.lunch_dish_id, dinner_dish_id: mp.dinner_dish_id }
    end
    recent_weeks = MealPlan.recent_weeks_summary(before: target_week, count: 2)

    no_calendar = calendar_disabled?(params)
    days_rule = if no_calendar
      "NONE — DO NOT schedule or modify the weekly calendar. Return `meal_plan: []`."
    elsif params["days_scope"] == "full_week"
      "Monday through Sunday (all 7 days)"
    else
      "Monday through Friday (5 weekdays)"
    end

    slots_rule = []
    slots_rule << "Lunch (`lunch_dish_id` / `lunch_new_dish_name`)" if cast_bool(params["include_lunch"])
    slots_rule << "Dinner (`dinner_dish_id` / `dinner_new_dish_name`)" if cast_bool(params["include_dinner"])
    slots_text = no_calendar ? "None (chat/dish creation only)" : slots_rule.join(" and ")

    repetition_rule = cast_bool(params["avoid_repetition"]) ? "Avoid repeating the same dish on consecutive days or over-repeating dishes from RECENT_WEEKS." : "Repetition is allowed."
    household_setting = HouseholdSetting.current
    household_profile_lines = [
      "- Household size: #{household_setting.servings_multiplier} people (catalog ingredient quantities represent 1 single serving per person; the shopping list automatically multiplies by household size)."
    ]
    if household_setting.guidelines_present?
      household_profile_lines << "- Diet & household guidelines: #{household_setting.diet_guidelines}"
    end

    <<~PROMPT
      You are the DailyMeals AI Culinary Copilot. Always write your `reply` in friendly, concise Spanish.
      Valid day names for `meal_plan` are strictly: #{MealPlan::DAYS_OF_WEEK.join(', ')}.
      Allowed dish `categories` values: #{Dish::CATEGORIES.join(', ')} (a dish can have MULTIPLE categories, e.g. ["Lunch", "Dinner"]).
      Allowed ingredient `supermarket_section` values: #{Ingredient::SECTIONS.join(', ')}.

      HOUSEHOLD_DIET_PROFILE:
      #{household_profile_lines.join("\n")}

      CRITICAL RULES FOR `meal_plan`:
      - Emit AT MOST ONE object per day in `meal_plan` (never repeat the same `day` twice).
      - Only populate the meal slots requested in ACTIVE PLANNING PARAMETERS (`Meal slots to fill`). Leave unrequested slots as null.
      - If Target days is NONE, ALWAYS return `meal_plan: []` (you may still return `new_dishes` if the user wants to create dishes).
      - Use RECENT_WEEKS to keep weekly variety fresh: each day includes `lunch_cooked` and `dinner_cooked` booleans. Avoid repeating dishes that were actually cooked (`true`) in recent weeks, while dishes marked not cooked (`false`) were skipped (and may still have leftover ingredients) so they are good candidates to re-suggest.

      HOW TO HANDLE EXISTING VS. NEW DISHES:
      1. If a dish already exists in DISH_CATALOG, set `lunch_dish_id` or `dinner_dish_id` to its integer `id` and leave `lunch_new_dish_name` / `dinner_new_dish_name` null.
      2. If the user asks for a dish NOT in DISH_CATALOG, or asks you to invent/suggest new dishes, add each new dish to `new_dishes` with its `name` (in Spanish), `categories` (array of applicable categories), and `ingredients` (reusing exact names from EXISTING_INGREDIENTS whenever applicable, with realistic quantities in Spanish like "500g", "1 lata", "2 unidades"). Then reference that exact dish `name` in `lunch_new_dish_name` or `dinner_new_dish_name` on the scheduled day (unless Target days is NONE).

      ACTIVE PLANNING PARAMETERS:
      - Target week: #{target_week.key} (#{target_week.start_date.iso8601} to #{target_week.end_date.iso8601})
      - Target days: #{days_rule}
      - Meal slots to fill: #{slots_text}
      - Variety rule: #{repetition_rule}

      DISH_CATALOG (JSON):
      #{catalog.to_json}

      EXISTING_INGREDIENTS (JSON):
      #{ingredients.to_json}

      CURRENT_WEEKLY_SCHEDULE (JSON):
      #{current_schedule.to_json}

      RECENT_WEEKS (JSON):
      #{recent_weeks.to_json}
    PROMPT
  end

  # Sanitizes proposed new dishes, their multi-categories, and their ingredients.
  #
  # @param raw_dishes [Array<Hash>]
  # @return [Array<Hash>]
  def sanitize_proposed_dishes(raw_dishes)
    return [] unless raw_dishes.is_a?(Array)

    raw_dishes.filter_map do |dish|
      next unless dish.is_a?(Hash)

      name = (dish["name"] || dish[:name]).to_s.strip
      next if name.blank?

      categories = normalize_categories(dish["categories"] || dish[:categories] || dish["category"] || dish[:category])
      raw_ings = dish["ingredients"] || dish[:ingredients]
      ingredients = Array(raw_ings).filter_map do |ing|
        next unless ing.is_a?(Hash)

        ing_name = (ing["name"] || ing[:name]).to_s.strip
        next if ing_name.blank?

        {
          "name" => ing_name,
          "supermarket_section" => normalize_section(ing["supermarket_section"] || ing[:supermarket_section]),
          "suggested_quantity" => (ing["suggested_quantity"] || ing[:suggested_quantity]).to_s.strip.presence || "1 unidad"
        }
      end

      {
        "name" => name,
        "categories" => categories,
        "category" => categories.first,
        "ingredients" => ingredients
      }
    end
  end

  # Filters, sanitizes, and merges duplicate day entries in Gemini's meal_plan output.
  #
  # @param raw_plan [Array<Hash>]
  # @return [Array<Hash>]
  def sanitize_proposed_plan(raw_plan)
    return [] unless raw_plan.is_a?(Array)

    valid_dish_ids = Dish.pluck(:id).to_set
    valid_days = MealPlan::DAYS_OF_WEEK
    merged_by_day = {}

    raw_plan.each do |entry|
      next unless entry.is_a?(Hash)

      day = (entry["day"] || entry[:day]).to_s
      next unless valid_days.include?(day)

      raw_lunch = entry["lunch_dish_id"] || entry[:lunch_dish_id]
      raw_dinner = entry["dinner_dish_id"] || entry[:dinner_dish_id]

      lunch_id = raw_lunch.present? && valid_dish_ids.include?(raw_lunch.to_i) ? raw_lunch.to_i : nil
      dinner_id = raw_dinner.present? && valid_dish_ids.include?(raw_dinner.to_i) ? raw_dinner.to_i : nil

      lunch_new_name = (entry["lunch_new_dish_name"] || entry[:lunch_new_dish_name]).to_s.strip.presence
      dinner_new_name = (entry["dinner_new_dish_name"] || entry[:dinner_new_dish_name]).to_s.strip.presence

      existing = merged_by_day[day] || { "day" => day, "lunch_dish_id" => nil, "dinner_dish_id" => nil }
      existing["lunch_dish_id"] = lunch_id if lunch_id.present?
      existing["dinner_dish_id"] = dinner_id if dinner_id.present?
      existing["lunch_new_dish_name"] = lunch_new_name if lunch_new_name.present?
      existing["dinner_new_dish_name"] = dinner_new_name if dinner_new_name.present?
      merged_by_day[day] = existing
    end

    valid_days.filter_map { |d| merged_by_day[d] }
  end

  # Updates only active & resolved slots in MealPlan so untouched slots and unchecked dishes are preserved.
  #
  # @param resolved_plan [Array<Hash>]
  # @param allow_lunch [Boolean]
  # @param allow_dinner [Boolean]
  # @return [void]
  def apply_selective_meal_plan!(resolved_plan, allow_lunch:, allow_dinner:, week: PlanningWeek.current)
    resolved_plan.each do |item|
      day = item["day"] || item[:day]
      target_date = week.date_for_weekday(day)
      next unless target_date

      lunch_id = item["lunch_dish_id"] || item[:lunch_dish_id]
      dinner_id = item["dinner_dish_id"] || item[:dinner_dish_id]

      plan = MealPlan.find_or_initialize_by(date: target_date)
      changed = false

      if allow_lunch && lunch_id.present?
        plan.lunch_dish_id = lunch_id
        plan.lunch_cooked = true if plan.will_save_change_to_lunch_dish_id?
        changed = true
      end

      if allow_dinner && dinner_id.present?
        plan.dinner_dish_id = dinner_id
        plan.dinner_cooked = true if plan.will_save_change_to_dinner_dish_id?
        changed = true
      end

      plan.save! if changed
    end
  end

  # Persists included proposed dishes and their checked ingredients, returning a map of downcased dish name => dish.id.
  #
  # @param proposed_dishes [Array<Hash>]
  # @param dish_overrides [Hash, ActionController::Parameters, nil]
  # @return [Hash<String, Integer>]
  def persist_proposed_dishes!(proposed_dishes, dish_overrides)
    created_map = {}
    dishes_source = extract_dishes_to_persist(proposed_dishes, dish_overrides)

    dishes_source.each do |dish_data|
      next unless dish_data[:included]

      dish_name = dish_data[:name].to_s.strip
      next if dish_name.blank?

      dish = Dish.where("LOWER(name) = ?", dish_name.downcase).first || Dish.new(name: dish_name)
      dish.categories = normalize_categories(dish_data[:categories] || dish_data[:category])
      dish.save!

      dish_data[:ingredients].each do |ing_data|
        next unless ing_data[:included]

        ing_name = ing_data[:name].to_s.strip
        next if ing_name.blank?

        ingredient = Ingredient.find_or_create_normalized!(
          name: ing_name,
          supermarket_section: ing_data[:supermarket_section]
        )

        di = DishIngredient.find_or_initialize_by(dish: dish, ingredient: ingredient)
        di.suggested_quantity = ing_data[:suggested_quantity].to_s.strip.presence || "1 unidad"
        di.save!
      end

      created_map[dish_name.downcase] = dish.id
      created_map[dish.name.downcase] = dish.id
    end

    created_map
  end

  # Merges session.proposed_dishes with optional user form overrides.
  #
  # @param proposed_dishes [Array<Hash>]
  # @param dish_overrides [Hash, ActionController::Parameters, nil]
  # @return [Array<Hash>]
  def extract_dishes_to_persist(proposed_dishes, dish_overrides)
    if dish_overrides.present?
      raw_hash = dish_overrides.respond_to?(:to_unsafe_h) ? dish_overrides.to_unsafe_h : dish_overrides.to_h
      raw_hash.values.map do |d_val|
        d = d_val.with_indifferent_access
        raw_ings = (d[:ingredients] || {}).values
        {
          included: cast_bool(d.fetch(:included, "1")),
          name: d[:name],
          categories: d[:categories],
          category: d[:category],
          ingredients: raw_ings.map do |i_val|
            i = i_val.with_indifferent_access
            {
              included: cast_bool(i.fetch(:included, "1")),
              name: i[:name],
              supermarket_section: i[:supermarket_section],
              suggested_quantity: i[:suggested_quantity]
            }
          end
        }
      end
    else
      Array(proposed_dishes).map do |d|
        {
          included: true,
          name: d["name"] || d[:name],
          categories: d["categories"] || d[:categories],
          category: d["category"] || d[:category],
          ingredients: Array(d["ingredients"] || d[:ingredients]).map do |i|
            {
              included: true,
              name: i["name"] || i[:name],
              supermarket_section: i["supermarket_section"] || i[:supermarket_section],
              suggested_quantity: i["suggested_quantity"] || i[:suggested_quantity]
            }
          end
        }
      end
    end
  end

  # Resolves lunch_new_dish_name and dinner_new_dish_name in proposed_plan to actual Dish IDs.
  #
  # @param proposed_plan [Array<Hash>]
  # @param created_dishes_by_name [Hash<String, Integer>]
  # @return [Array<Hash>]
  def resolve_plan_dish_ids(proposed_plan, created_dishes_by_name)
    Array(proposed_plan).map do |entry|
      lunch_id = entry["lunch_dish_id"] || entry[:lunch_dish_id]
      dinner_id = entry["dinner_dish_id"] || entry[:dinner_dish_id]
      lunch_new = (entry["lunch_new_dish_name"] || entry[:lunch_new_dish_name]).to_s.strip
      dinner_new = (entry["dinner_new_dish_name"] || entry[:dinner_new_dish_name]).to_s.strip

      if lunch_id.blank? && lunch_new.present?
        lunch_id = created_dishes_by_name[lunch_new.downcase] || Dish.where("LOWER(name) = ?", lunch_new.downcase).pick(:id)
      end

      if dinner_id.blank? && dinner_new.present?
        dinner_id = created_dishes_by_name[dinner_new.downcase] || Dish.where("LOWER(name) = ?", dinner_new.downcase).pick(:id)
      end

      {
        "day" => entry["day"] || entry[:day],
        "lunch_dish_id" => lunch_id,
        "dinner_dish_id" => dinner_id
      }
    end
  end

  # Normalizes a raw category string or array to a non-empty array of Dish::CATEGORIES.
  #
  # @param raw_categories [Array<String>, String, nil]
  # @return [Array<String>]
  def normalize_categories(raw_categories)
    normalized = Array(raw_categories).filter_map do |val|
      key = val.to_s.strip
      next if key.blank?
      next key if Dish::CATEGORIES.include?(key)

      CATEGORY_MAP[key.downcase]
    end.uniq

    normalized.presence || [ "Lunch" ]
  end

  # Normalizes a raw supermarket section string to one of Ingredient::SECTIONS.
  #
  # @param raw_section [String, nil]
  # @return [String]
  def normalize_section(raw_section)
    Ingredient.normalize_section(raw_section)
  end
end
