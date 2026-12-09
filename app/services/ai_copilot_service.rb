# Service to handle 3-phase conversational AI Copilot planning with Gemini,
# "Platos en la mira" shortlist curation, on-the-fly dish and ingredient creation,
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

  # Conducts a conversational turn with Gemini.
  # - In Phase 1 (discussing): uses DISCUSSION_SCHEMA (never writes proposed_plan),
  #   updates shortlist, proposed_dishes, and ready_to_generate.
  # - In Phase 3 (proposed): uses RESPONSE_SCHEMA to refine the existing proposed_plan.
  #
  # @param session [AiChatSession] The active chat session.
  # @param user_message [String] Natural language prompt from the owner.
  # @param parameters [Hash] Planning parameters selected in the UI.
  # @param target_week [String, nil] Optional ISO week key (e.g. "2026-W50") validated strictly.
  # @return [AiChatMessage] The persisted assistant message.
  def converse!(session:, user_message:, parameters: {}, target_week: nil)
    ensure_latest_schema_cache!
    merged_params = normalize_parameters(session.effective_parameters.merge(parameters.to_h.stringify_keys))
    cleaned_message = user_message.to_s.strip
    parsed_target_week = PlanningWeek.parse_strict(target_week)
    resolved_target_week = parsed_target_week || session.target_week

    history = session.ai_chat_messages.map { |msg| { role: msg.role, content: msg.content } }
    history << { role: "user", content: cleaned_message }

    if session.discussing?
      converse_discussion!(
        session: session,
        cleaned_message: cleaned_message,
        history: history,
        merged_params: merged_params,
        parsed_target_week: parsed_target_week,
        resolved_target_week: resolved_target_week
      )
    else
      converse_refinement!(
        session: session,
        cleaned_message: cleaned_message,
        history: history,
        merged_params: merged_params,
        parsed_target_week: parsed_target_week,
        resolved_target_week: resolved_target_week
      )
    end
  end

  # Phase 2: Generates a structured weekly menu proposal from the full conversation history,
  # curated shortlist, current target-week schedule, and recent cooked/skipped history.
  # Transitions the session to phase "proposed".
  #
  # @param session [AiChatSession]
  # @param parameters [Hash, nil] Optional updated planning parameters.
  # @param target_week [String, nil] Optional ISO week key.
  # @return [AiChatMessage] The persisted assistant message.
  def generate_menu!(session:, parameters: nil, target_week: nil)
    ensure_latest_schema_cache!
    merged_params = normalize_parameters(
      session.effective_parameters.merge((parameters || {}).to_h.stringify_keys)
    )
    parsed_target_week = PlanningWeek.parse_strict(target_week)
    resolved_target_week = parsed_target_week || session.target_week

    history = session.ai_chat_messages.map { |msg| { role: msg.role, content: msg.content } }
    history << {
      role: "user",
      content: "Genera ahora el menú semanal completo usando los platos en la mira y lo conversado."
    }

    response = client.generate_plan_response(
      system_instruction: build_plan_system_instruction(
        merged_params,
        target_week: resolved_target_week,
        shortlist: session.shortlist
      ),
      messages: history
    )

    sanitized_dishes = merge_proposed_dishes(session.proposed_dishes, sanitize_proposed_dishes(response[:new_dishes]))
    sanitized_plan = sanitize_proposed_plan(response[:meal_plan])

    assistant_message = nil
    ActiveRecord::Base.transaction do
      session_attrs = {
        parameters: merged_params,
        status: "active",
        phase: "proposed",
        proposed_plan: sanitized_plan,
        proposed_dishes: sanitized_dishes,
        ready_to_generate: false
      }
      session_attrs[:week_start_date] = resolved_target_week.start_date if parsed_target_week || session.week_start_date.nil?

      assistant_message = session.ai_chat_messages.create!(
        role: "assistant",
        content: response[:reply].presence || "He generado la propuesta de menú semanal.",
        proposed_plan: sanitized_plan,
        proposed_dishes: sanitized_dishes
      )

      session.update!(session_attrs)
    end

    assistant_message
  end

  # Removes a dish from the session's "Platos en la mira" shortlist (case-insensitive) and persists.
  #
  # @param session [AiChatSession]
  # @param name [String] Dish name to remove.
  # @return [AiChatSession]
  def remove_shortlist_item!(session, name:)
    ensure_latest_schema_cache!
    target = name.to_s.strip.downcase
    updated = Array(session.shortlist).reject do |item|
      (item["name"] || item[:name]).to_s.strip.downcase == target
    end
    session.update!(shortlist: updated)
    session
  end

  # Returns a session from Phase 3 ("proposed") back to Phase 1 ("discussing"),
  # clearing proposed_plan while preserving shortlist and proposed_dishes.
  #
  # @param session [AiChatSession]
  # @return [AiChatSession]
  def back_to_discussion!(session)
    ensure_latest_schema_cache!
    session.update!(phase: "discussing", proposed_plan: [])
    session
  end

  # Atomically creates any included proposed_dishes (and their checked ingredients with overridden quantities)
  # and, when in Phase 3 ("proposed"), merges optional plan_overrides and applies resolved MealPlan slots
  # to session.target_week before resetting the session back to "discussing".
  #
  # @param session [AiChatSession]
  # @param dish_overrides [Hash, ActionController::Parameters, nil] Optional user overrides for checkboxes and quantities.
  # @param plan_overrides [Hash, ActionController::Parameters, nil] Optional per-day slot overrides from the editable review grid.
  # @return [Boolean] true if applied successfully.
  def apply_session_plan!(session, dish_overrides: nil, plan_overrides: nil)
    ensure_latest_schema_cache!

    if session.discussing?
      return false if session.proposed_dishes.blank?

      ActiveRecord::Base.transaction do
        created_dishes_by_name = persist_proposed_dishes!(session.proposed_dishes, dish_overrides)
        updated_shortlist = Array(session.shortlist).map do |item|
          name = (item["name"] || item[:name]).to_s
          dish_id = item["dish_id"] || item[:dish_id] || created_dishes_by_name[name.downcase]
          { "dish_id" => dish_id, "name" => name }
        end
        session.update!(proposed_dishes: [], shortlist: updated_shortlist)
      end
      return true
    end

    return false if session.proposed_plan.blank? && session.proposed_dishes.blank? && plan_overrides.blank?

    params = session.effective_parameters
    allow_lunch = cast_bool(params["include_lunch"])
    allow_dinner = cast_bool(params["include_dinner"])

    applied = false
    ActiveRecord::Base.transaction do
      created_dishes_by_name = persist_proposed_dishes!(session.proposed_dishes, dish_overrides)

      if session.proposed_plan.present? || plan_overrides.present?
        resolved_plan = if plan_overrides.present?
          resolve_plan_overrides(plan_overrides, session.proposed_plan, created_dishes_by_name)
        else
          resolve_plan_dish_ids(session.proposed_plan, created_dishes_by_name)
        end

        apply_selective_meal_plan!(
          resolved_plan,
          allow_lunch: allow_lunch,
          allow_dinner: allow_dinner,
          week: session.target_week
        )
      end

      session.update!(
        status: "applied",
        phase: "discussing",
        proposed_plan: [],
        proposed_dishes: [],
        shortlist: [],
        ready_to_generate: false
      )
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

    raw = lite_client.suggest_dish_ingredients(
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

  # Executes a Phase 1 (discussing) conversational turn using DISCUSSION_SCHEMA.
  # Never modifies session.proposed_plan.
  #
  # @return [AiChatMessage]
  def converse_discussion!(session:, cleaned_message:, history:, merged_params:, parsed_target_week:, resolved_target_week:)
    response = client.generate_discussion_response(
      system_instruction: build_discussion_system_instruction(
        merged_params,
        target_week: resolved_target_week,
        shortlist: session.shortlist
      ),
      messages: history
    )

    sanitized_new_dishes = sanitize_proposed_dishes(response[:new_dishes])
    merged_dishes = merge_proposed_dishes(session.proposed_dishes, sanitized_new_dishes)
    merged_shortlist = merge_shortlist(
      session.shortlist,
      dish_ids: response[:shortlisted_dish_ids],
      new_dish_names: response[:shortlisted_new_dish_names]
    )

    assistant_message = nil
    ActiveRecord::Base.transaction do
      session_attrs = {
        parameters: merged_params,
        status: "active",
        shortlist: merged_shortlist,
        proposed_dishes: merged_dishes,
        ready_to_generate: cast_bool(response[:ready_to_generate])
      }
      session_attrs[:week_start_date] = resolved_target_week.start_date if parsed_target_week || session.week_start_date.nil?
      session.update!(session_attrs)

      session.ai_chat_messages.create!(
        role: "user",
        content: cleaned_message
      )

      assistant_message = session.ai_chat_messages.create!(
        role: "assistant",
        content: response[:reply].presence || "¿Qué más te provoca incluir esta semana?",
        proposed_plan: [],
        proposed_dishes: sanitized_new_dishes
      )
    end

    assistant_message
  end

  # Executes a Phase 3 (proposed) refinement turn using RESPONSE_SCHEMA.
  #
  # @return [AiChatMessage]
  def converse_refinement!(session:, cleaned_message:, history:, merged_params:, parsed_target_week:, resolved_target_week:)
    response = client.generate_plan_response(
      system_instruction: build_refinement_system_instruction(
        merged_params,
        target_week: resolved_target_week,
        shortlist: session.shortlist,
        current_proposed_plan: session.proposed_plan
      ),
      messages: history
    )

    sanitized_new_dishes = sanitize_proposed_dishes(response[:new_dishes])
    merged_dishes = merge_proposed_dishes(session.proposed_dishes, sanitized_new_dishes)
    sanitized_plan = sanitize_proposed_plan(response[:meal_plan])

    assistant_message = nil
    ActiveRecord::Base.transaction do
      session_attrs = {
        parameters: merged_params,
        status: "active",
        proposed_plan: sanitized_plan,
        proposed_dishes: merged_dishes
      }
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
        proposed_dishes: sanitized_new_dishes
      )
    end

    assistant_message
  end

  # Refreshes ActiveRecord column cache if a migration added new columns while the dev server was running.
  #
  # @return [void]
  def ensure_latest_schema_cache!
    required_session_cols = %w[proposed_dishes week_start_date phase shortlist ready_to_generate mode pending_pantry_changes]
    unless (required_session_cols - AiChatSession.column_names).empty?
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
    required_ingredient_cols = %w[stock_status stock_quantity stock_updated_at]
    unless (required_ingredient_cols - Ingredient.column_names).empty?
      Ingredient.connection.schema_cache.clear!
      Ingredient.reset_column_information
    end
  end

  # Lazily instantiates the full-Flash GeminiClient for menu planning.
  #
  # @return [GeminiClient]
  def client
    @gemini_client ||= GeminiClient.new(profile: :menu)
  end

  # Lazily instantiates a Flash-Lite GeminiClient for fast dish ingredient autocomplete.
  #
  # @return [GeminiClient]
  def lite_client
    @gemini_client || GeminiClient.new(profile: :lite)
  end

  # Normalizes planning parameters, converting legacy days_scope "none" to "weekdays".
  #
  # @param params [Hash]
  # @return [Hash]
  def normalize_parameters(params)
    normalized = params.stringify_keys
    normalized["days_scope"] = "weekdays" if normalized["days_scope"].to_s == "none"
    normalized
  end

  # Casts form/JSON boolean values cleanly.
  #
  # @param value [Object]
  # @return [Boolean]
  def cast_bool(value)
    ActiveModel::Type::Boolean.new.cast(value)
  end

  # Shared context block (household diet profile, catalog, ingredients, schedule, recent weeks).
  #
  # @param params [Hash]
  # @param target_week [PlanningWeek]
  # @return [Hash]
  def build_shared_context(params, target_week:)
    catalog = Dish.order(:name).map do |d|
      { id: d.id, name: d.name, categories: d.effective_categories }
    end
    all_ingredients = Ingredient.order(:name).to_a
    ingredients = all_ingredients.map { |i| { name: i.name, supermarket_section: i.supermarket_section } }
    current_schedule = MealPlan.in_week(target_week).map do |mp|
      { day: mp.day_of_week, lunch_dish_id: mp.lunch_dish_id, dinner_dish_id: mp.dinner_dish_id }
    end
    recent_weeks = MealPlan.recent_weeks_summary(before: target_week, count: 2)

    days_rule = params["days_scope"] == "full_week" ? "Monday through Sunday (all 7 days)" : "Monday through Friday (5 weekdays)"

    slots_rule = []
    slots_rule << "Lunch (`lunch_dish_id` / `lunch_new_dish_name`)" if cast_bool(params["include_lunch"])
    slots_rule << "Dinner (`dinner_dish_id` / `dinner_new_dish_name`)" if cast_bool(params["include_dinner"])
    slots_text = slots_rule.presence&.join(" and ") || "None"

    repetition_rule = cast_bool(params["avoid_repetition"]) ? "Avoid repeating the same dish on consecutive days or over-repeating dishes from RECENT_WEEKS." : "Repetition is allowed."
    household_setting = HouseholdSetting.current
    household_profile_lines = [
      "- Household size: #{household_setting.servings_multiplier} people (catalog ingredient quantities represent 1 single serving per person; the shopping list automatically multiplies by household size)."
    ]
    if household_setting.guidelines_present?
      household_profile_lines << "- Diet & household guidelines: #{household_setting.diet_guidelines}"
    end

    pantry_inventory = all_ingredients
                       .select(&:available_at_home?)
                       .sort_by { |ing| [ ing.supermarket_section, ing.name ] }
                       .map do |ing|
      {
        id: ing.id,
        name: ing.name,
        supermarket_section: ing.supermarket_section,
        pantry_staple: ing.pantry_staple?,
        stock_status: ing.stock_status,
        stock_quantity: ing.stock_quantity,
        updated_days_ago: ing.stock_age_days,
        stale: ing.stale_perishable?
      }
    end
    ad_hoc_pantry_items = PantryItem.in_pantry.ordered_for_pantry.map do |item|
      {
        id: item.id,
        name: item.name,
        stock_status: item.stock_status,
        stock_quantity: item.stock_quantity,
        notes: item.notes,
        updated_days_ago: item.stock_age_days,
        stale: item.stale_perishable?
      }
    end
    prioritize_pantry = cast_bool(params["prioritize_pantry"]) || false
    prioritize_pantry_rule = prioritize_pantry ?
      "YES — strongly prioritize dishes that use `in_stock` perishables first, then `in_stock` pantry staples." :
      "No (use PANTRY_INVENTORY as helpful context, but variety and cravings come first)."

    {
      catalog: catalog,
      ingredients: ingredients,
      current_schedule: current_schedule,
      recent_weeks: recent_weeks,
      pantry_inventory: pantry_inventory,
      ad_hoc_pantry_items: ad_hoc_pantry_items,
      prioritize_pantry_rule: prioritize_pantry_rule,
      current_date_caracas: Date.current.iso8601,
      days_rule: days_rule,
      slots_text: slots_text,
      repetition_rule: repetition_rule,
      household_profile: household_profile_lines.join("\n")
    }
  end

  # Constructs the Phase 1 (Discussion) system prompt where Gemini acts as a culinary planning partner.
  #
  # @param params [Hash]
  # @param target_week [PlanningWeek]
  # @param shortlist [Array<Hash>]
  # @return [String]
  def build_discussion_system_instruction(params, target_week:, shortlist: [])
    ctx = build_shared_context(params, target_week: target_week)

    <<~PROMPT
      You are the DailyMeals AI Culinary Planning Partner in Phase 1 (Conversational Discussion).
      Always write your `reply` in friendly, concise Spanish.
      Allowed dish `categories` values: #{Dish::CATEGORIES.join(', ')} (a dish can have MULTIPLE categories, e.g. ["Lunch", "Dinner"]).
      Allowed ingredient `supermarket_section` values: #{Ingredient::SECTIONS.join(', ')}.

      HOUSEHOLD_DIET_PROFILE:
      #{ctx[:household_profile]}

      PHASE 1 CONVERSATION RULES:
      - DO NOT generate or output a day-by-day weekly schedule yet. The user will click "Generar menú de la semana" when ready.
      - Ask 1-2 short, practical questions per turn to understand cravings, dislikes, proteins/ingredients already on hand, or busy days.
      - Check DISH_CATALOG before suggesting new dishes. Add any existing catalog dishes agreed upon or strongly considered to `shortlisted_dish_ids`.
      - If the user asks for or agrees to a dish NOT in DISH_CATALOG, add its full definition (Spanish `name`, `categories`, single-serving `ingredients` reusing exact names from EXISTING_INGREDIENTS) to `new_dishes`, AND include its exact `name` in `shortlisted_new_dish_names`.
      - Use RECENT_WEEKS (where `lunch_cooked` / `dinner_cooked` indicate whether each dish was actually cooked) to avoid suggesting recently cooked dishes while treating uncooked (`false`) dishes as good candidates to reuse.
      - Set `ready_to_generate` to `true` once you have enough preferences or shortlisted dishes to assemble a great weekly menu; otherwise keep it `false`.

      ACTIVE PLANNING PARAMETERS:
      - CURRENT_DATE_CARACAS: #{ctx[:current_date_caracas]}
      - Target week: #{target_week.key} (#{target_week.start_date.iso8601} to #{target_week.end_date.iso8601})
      - Target days: #{ctx[:days_rule]}
      - Meal slots to fill: #{ctx[:slots_text]}
      - Variety rule: #{ctx[:repetition_rule]}
      - Prioritize pantry: #{ctx[:prioritize_pantry_rule]}
      - Pantry temporal guidance: Compare CURRENT_DATE_CARACAS against Target week. Perishables (`pantry_staple: false`) updated recently are great for the current week or early next week, but do not assume fresh produce will last into distant weeks or when `stale: true` (mention or ask before relying on stale items).
      - Leftovers & ad-hoc fridge items priority: Items in AD_HOC_PANTRY_AND_LEFTOVERS spoil fastest — prioritize suggesting or pairing fresh leftovers (`stale: false`) early in the week (Monday–Tuesday), and warn/ask before relying on any item with `stale: true` (> 7 days). Never add ad-hoc leftovers as reusable catalog ingredients in `new_dishes`.

      PANTRY_INVENTORY (JSON):
      #{ctx[:pantry_inventory].to_json}

      AD_HOC_PANTRY_AND_LEFTOVERS (JSON):
      #{ctx[:ad_hoc_pantry_items].to_json}

      CURRENT_SHORTLIST ("Platos en la mira", JSON):
      #{Array(shortlist).to_json}

      DISH_CATALOG (JSON):
      #{ctx[:catalog].to_json}

      EXISTING_INGREDIENTS (JSON):
      #{ctx[:ingredients].to_json}

      CURRENT_WEEKLY_SCHEDULE (JSON):
      #{ctx[:current_schedule].to_json}

      RECENT_WEEKS (JSON):
      #{ctx[:recent_weeks].to_json}
    PROMPT
  end

  # Constructs the Phase 2 (Menu Generation) system prompt using the full conversation and shortlist.
  #
  # @param params [Hash]
  # @param target_week [PlanningWeek]
  # @param shortlist [Array<Hash>]
  # @return [String]
  def build_plan_system_instruction(params, target_week:, shortlist: [])
    ctx = build_shared_context(params, target_week: target_week)

    <<~PROMPT
      You are the DailyMeals AI Culinary Copilot generating a weekly menu proposal (Phase 2).
      Always write your `reply` in friendly, concise Spanish summarizing the proposed weekly schedule.
      Valid day names for `meal_plan` are strictly: #{MealPlan::DAYS_OF_WEEK.join(', ')}.
      Allowed dish `categories` values: #{Dish::CATEGORIES.join(', ')} (a dish can have MULTIPLE categories, e.g. ["Lunch", "Dinner"]).
      Allowed ingredient `supermarket_section` values: #{Ingredient::SECTIONS.join(', ')}.

      HOUSEHOLD_DIET_PROFILE:
      #{ctx[:household_profile]}

      CRITICAL RULES FOR `meal_plan`:
      - Emit AT MOST ONE object per day in `meal_plan` (never repeat the same `day` twice).
      - Prioritize including the dishes listed in SHORTLIST ("Platos en la mira") across the requested days.
      - Only populate the meal slots requested in ACTIVE PLANNING PARAMETERS (`Meal slots to fill`). Leave unrequested slots as null.
      - Use RECENT_WEEKS to keep weekly variety fresh: each day includes `lunch_cooked` and `dinner_cooked` booleans. Avoid repeating dishes that were actually cooked (`true`) in recent weeks, while dishes marked not cooked (`false`) were skipped (and may still have leftover ingredients) so they are good candidates to re-suggest.

      HOW TO HANDLE EXISTING VS. NEW DISHES:
      1. If a dish already exists in DISH_CATALOG, set `lunch_dish_id` or `dinner_dish_id` to its integer `id` and leave `lunch_new_dish_name` / `dinner_new_dish_name` null.
      2. If a dish is NOT in DISH_CATALOG, add it to `new_dishes` with its `name` (in Spanish), `categories` (array of applicable categories), and single-serving `ingredients` (reusing exact names from EXISTING_INGREDIENTS whenever applicable, with realistic quantities in Spanish like "120g", "1 lata", "2 unidades"). Then reference that exact dish `name` in `lunch_new_dish_name` or `dinner_new_dish_name` on the scheduled day.

      ACTIVE PLANNING PARAMETERS:
      - CURRENT_DATE_CARACAS: #{ctx[:current_date_caracas]}
      - Target week: #{target_week.key} (#{target_week.start_date.iso8601} to #{target_week.end_date.iso8601})
      - Target days: #{ctx[:days_rule]}
      - Meal slots to fill: #{ctx[:slots_text]}
      - Variety rule: #{ctx[:repetition_rule]}
      - Prioritize pantry: #{ctx[:prioritize_pantry_rule]}
      - Pantry temporal guidance: Compare CURRENT_DATE_CARACAS against Target week. Perishables (`pantry_staple: false`) updated recently are ideal for the current week or early next week, but do not assume fresh items will stay fresh into distant weeks or when `stale: true`.
      - Leftovers & ad-hoc fridge items priority: Items in AD_HOC_PANTRY_AND_LEFTOVERS spoil fastest — prioritize pairing or consuming fresh leftovers (`stale: false`) early in the week (Monday–Tuesday) and mention them in your Spanish `reply`. Never add ad-hoc leftovers as reusable catalog ingredients in `new_dishes`.

      PANTRY_INVENTORY (JSON):
      #{ctx[:pantry_inventory].to_json}

      AD_HOC_PANTRY_AND_LEFTOVERS (JSON):
      #{ctx[:ad_hoc_pantry_items].to_json}

      SHORTLIST ("Platos en la mira", JSON):
      #{Array(shortlist).to_json}

      DISH_CATALOG (JSON):
      #{ctx[:catalog].to_json}

      EXISTING_INGREDIENTS (JSON):
      #{ctx[:ingredients].to_json}

      CURRENT_WEEKLY_SCHEDULE (JSON):
      #{ctx[:current_schedule].to_json}

      RECENT_WEEKS (JSON):
      #{ctx[:recent_weeks].to_json}
    PROMPT
  end

  # Constructs the Phase 3 (Refinement) system prompt to apply targeted tweaks while preserving untouched slots.
  #
  # @param params [Hash]
  # @param target_week [PlanningWeek]
  # @param shortlist [Array<Hash>]
  # @param current_proposed_plan [Array<Hash>]
  # @return [String]
  def build_refinement_system_instruction(params, target_week:, shortlist: [], current_proposed_plan: [])
    base = build_plan_system_instruction(params, target_week: target_week, shortlist: shortlist)

    <<~PROMPT
      #{base}

      PHASE 3 REFINEMENT INSTRUCTIONS:
      - The user is reviewing CURRENT_PROPOSED_PLAN below and asking for specific tweaks.
      - Apply ONLY the requested changes and PRESERVE all untouched days and slots from CURRENT_PROPOSED_PLAN.
      - Return the complete updated `meal_plan` (including the preserved days and slots).

      CURRENT_PROPOSED_PLAN (JSON):
      #{Array(current_proposed_plan).to_json}
    PROMPT
  end

  # Merges sanitized shortlist items from Gemini into the existing shortlist, deduplicated case-insensitively.
  #
  # @param existing_shortlist [Array<Hash>]
  # @param dish_ids [Array<Integer>]
  # @param new_dish_names [Array<String>]
  # @return [Array<Hash>]
  def merge_shortlist(existing_shortlist, dish_ids:, new_dish_names:)
    merged = []
    index_by_downcase = {}

    upsert = lambda do |dish_id, name|
      cleaned = name.to_s.strip
      return if cleaned.blank?

      key = cleaned.downcase
      if index_by_downcase.key?(key)
        existing_entry = merged[index_by_downcase[key]]
        existing_entry["dish_id"] = dish_id if existing_entry["dish_id"].nil? && dish_id.present?
      else
        index_by_downcase[key] = merged.length
        merged << { "dish_id" => dish_id, "name" => cleaned }
      end
    end

    Array(existing_shortlist).each do |item|
      next unless item.is_a?(Hash)

      upsert.call(item["dish_id"] || item[:dish_id], item["name"] || item[:name])
    end

    ids = Array(dish_ids).map(&:to_i).select(&:positive?).uniq
    if ids.any?
      Dish.where(id: ids).order(:id).each do |dish|
        upsert.call(dish.id, dish.name)
      end
    end

    cleaned_new_names = Array(new_dish_names).map { |n| n.to_s.strip }.reject(&:blank?).uniq
    if cleaned_new_names.any?
      existing_by_downcase = Dish.where("LOWER(name) IN (?)", cleaned_new_names.map(&:downcase))
                                 .index_by { |d| d.name.downcase }
      cleaned_new_names.each do |raw_name|
        matched = existing_by_downcase[raw_name.downcase]
        if matched
          upsert.call(matched.id, matched.name)
        else
          upsert.call(nil, raw_name)
        end
      end
    end

    merged
  end

  # Merges newly proposed dishes into existing proposed_dishes, deduplicated case-insensitively by name.
  #
  # @param existing_dishes [Array<Hash>]
  # @param new_dishes [Array<Hash>]
  # @return [Array<Hash>]
  def merge_proposed_dishes(existing_dishes, new_dishes)
    merged = []
    index_by_downcase = {}

    (Array(existing_dishes) + Array(new_dishes)).each do |dish|
      next unless dish.is_a?(Hash)

      name = (dish["name"] || dish[:name]).to_s.strip
      next if name.blank?

      key = name.downcase
      if index_by_downcase.key?(key)
        merged[index_by_downcase[key]] = dish
      else
        index_by_downcase[key] = merged.length
        merged << dish
      end
    end

    merged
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
        plan.lunch_cooked = true
        changed = true
      end

      if allow_dinner && dinner_id.present?
        plan.dinner_dish_id = dinner_id
        plan.dinner_cooked = true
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
    if dish_overrides.present? && (dish_overrides.is_a?(Hash) || dish_overrides.respond_to?(:to_unsafe_h))
      raw_hash = dish_overrides.respond_to?(:to_unsafe_h) ? dish_overrides.to_unsafe_h : dish_overrides.to_h
      raw_hash.values.filter_map do |d_val|
        next unless d_val.is_a?(Hash)

        d = d_val.with_indifferent_access
        raw_ings = d[:ingredients].is_a?(Hash) ? d[:ingredients].values : []
        {
          included: cast_bool(d.fetch(:included, "1")),
          name: d[:name],
          categories: d[:categories],
          category: d[:category],
          ingredients: raw_ings.filter_map do |i_val|
            next unless i_val.is_a?(Hash)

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
  def resolve_plan_dish_ids(proposed_plan, created_dishes_by_name, dish_ids_by_name: nil)
    by_name = dish_ids_by_name || Dish.pluck(:id, :name).each_with_object({}) { |(id, name), h| h[name.downcase] = id }

    Array(proposed_plan).map do |entry|
      lunch_id = entry["lunch_dish_id"] || entry[:lunch_dish_id]
      dinner_id = entry["dinner_dish_id"] || entry[:dinner_dish_id]
      lunch_new = (entry["lunch_new_dish_name"] || entry[:lunch_new_dish_name]).to_s.strip
      dinner_new = (entry["dinner_new_dish_name"] || entry[:dinner_new_dish_name]).to_s.strip

      if lunch_id.blank? && lunch_new.present?
        lunch_id = created_dishes_by_name[lunch_new.downcase] || by_name[lunch_new.downcase]
      end

      if dinner_id.blank? && dinner_new.present?
        dinner_id = created_dishes_by_name[dinner_new.downcase] || by_name[dinner_new.downcase]
      end

      {
        "day" => entry["day"] || entry[:day],
        "lunch_dish_id" => lunch_id,
        "dinner_dish_id" => dinner_id
      }
    end
  end

  # Resolves user-edited plan_overrides from the Phase 3 review grid into Dish IDs.
  # Values may be integer Dish IDs, "new:<dish_name>" referencing a newly created dish, or "" (leave untouched).
  #
  # @param plan_overrides [Hash, ActionController::Parameters]
  # @param proposed_plan [Array<Hash>]
  # @param created_dishes_by_name [Hash<String, Integer>]
  # @return [Array<Hash>]
  def resolve_plan_overrides(plan_overrides, proposed_plan, created_dishes_by_name)
    return resolve_plan_dish_ids(proposed_plan, created_dishes_by_name) unless plan_overrides.is_a?(Hash) || plan_overrides.respond_to?(:to_unsafe_h)

    raw = plan_overrides.respond_to?(:to_unsafe_h) ? plan_overrides.to_unsafe_h : plan_overrides.to_h
    overrides_by_day = raw.stringify_keys
    catalog_rows = Dish.pluck(:id, :name)
    valid_dish_ids = catalog_rows.map(&:first).to_set
    dish_ids_by_name = catalog_rows.each_with_object({}) { |(id, name), h| h[name.downcase] = id }
    fallback_by_day = resolve_plan_dish_ids(proposed_plan, created_dishes_by_name, dish_ids_by_name: dish_ids_by_name).index_by { |e| e["day"] }

    MealPlan::DAYS_OF_WEEK.filter_map do |day|
      if overrides_by_day.key?(day)
        day_override = overrides_by_day[day]
        next unless day_override.is_a?(Hash)

        day_override = day_override.stringify_keys
        fallback = fallback_by_day[day] || {}

        lunch_id = if day_override.key?("lunch_dish_id")
          resolve_override_slot_value(day_override["lunch_dish_id"], created_dishes_by_name, valid_dish_ids, dish_ids_by_name)
        else
          fallback["lunch_dish_id"]
        end

        dinner_id = if day_override.key?("dinner_dish_id")
          resolve_override_slot_value(day_override["dinner_dish_id"], created_dishes_by_name, valid_dish_ids, dish_ids_by_name)
        else
          fallback["dinner_dish_id"]
        end

        { "day" => day, "lunch_dish_id" => lunch_id, "dinner_dish_id" => dinner_id }
      elsif fallback_by_day.key?(day)
        fallback_by_day[day]
      end
    end
  end

  # Resolves a single slot override value ("", integer ID, or "new:<dish_name>") to a valid Dish ID or nil.
  #
  # @param raw_value [Object]
  # @param created_dishes_by_name [Hash<String, Integer>]
  # @param valid_dish_ids [Set<Integer>]
  # @param dish_ids_by_name [Hash<String, Integer>]
  # @return [Integer, nil]
  def resolve_override_slot_value(raw_value, created_dishes_by_name, valid_dish_ids, dish_ids_by_name)
    str = raw_value.to_s.strip
    return nil if str.blank?

    if str.start_with?("new:")
      dish_name = str.delete_prefix("new:").strip
      return nil if dish_name.blank?

      return created_dishes_by_name[dish_name.downcase] || dish_ids_by_name[dish_name.downcase]
    end

    dish_id = str.to_i
    valid_dish_ids.include?(dish_id) ? dish_id : nil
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
