# Service to handle intent-driven conversational AI Copilot planning with Gemini
# across a deterministic 2-week horizon, on-the-fly dish and ingredient creation,
# dish ingredient autocomplete, and JSON import/export.
class AiCopilotService
  NON_PROPOSING_INTENTS = %w[ask_today clarify_ambiguous decline_out_of_horizon].freeze
  VALID_SLOTS = %w[lunch dinner].freeze
  VALID_RULE_SCOPES = %w[temporary permanent].freeze
  MAX_QUICK_REPLIES = 4
  MAX_QUICK_REPLY_LENGTH = 80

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

  # Conducts a single intent-driven conversational turn with Gemini within the 2-week horizon.
  # Detects user intent from free text without requiring parameter panels, enforces horizon bounds
  # server-side, guarantees exact Spanish date echoing, and never overwrites existing proposals
  # during clarification or non-proposing turns.
  #
  # @param session [AiChatSession] The active chat session.
  # @param user_message [String] Natural language prompt from the owner.
  # @param parameters [Hash] Optional planning parameter overrides.
  # @param target_week [String, nil] Optional ISO week key (e.g. "2026-W51") validated strictly.
  # @return [AiChatMessage] The persisted assistant message.
  def converse!(session:, user_message:, parameters: {}, target_week: nil)
    ensure_latest_schema_cache!
    horizon = PlanningHorizon.current
    merged_params = normalize_parameters(session.effective_parameters.merge((parameters || {}).to_h.stringify_keys))
    cleaned_message = user_message.to_s.strip
    parsed_target_week = PlanningWeek.parse_strict(target_week)

    household_setting = HouseholdSetting.current
    history = session.ai_chat_messages.map { |msg| { role: msg.role, content: msg.content } }
    history << { role: "user", content: cleaned_message }

    response = client.generate_intent_response(
      system_instruction: build_intent_system_instruction(
        horizon: horizon,
        session: session,
        household_setting: household_setting
      ),
      messages: history
    )

    existing_proposed_dishes = Array(session.active_proposal&.proposed_dishes).presence || Array(session.proposed_dishes)
    processed = process_intent_response(
      response,
      horizon: horizon,
      existing_proposed_dishes: existing_proposed_dishes,
      session: session,
      household_setting: household_setting
    )

    persist_intent_turn!(
      session: session,
      cleaned_message: cleaned_message,
      processed: processed,
      horizon: horizon,
      merged_params: merged_params,
      parsed_target_week: parsed_target_week
    )
  end

  # Transitional action: generates a full-week proposal within the 2-week horizon using
  # INTENT_CHAT_SCHEMA and populates both proposed_changes and transitional proposed_plan.
  #
  # @param session [AiChatSession]
  # @param parameters [Hash, nil] Optional updated planning parameters.
  # @param target_week [String, nil] Optional ISO week key.
  # @return [AiChatMessage] The persisted assistant message.
  def generate_menu!(session:, parameters: nil, target_week: nil)
    ensure_latest_schema_cache!
    horizon = PlanningHorizon.current
    merged_params = normalize_parameters(
      session.effective_parameters.merge((parameters || {}).to_h.stringify_keys)
    )
    parsed_target_week = PlanningWeek.parse_strict(target_week)
    candidate_week = parsed_target_week || session.target_week
    resolved_target_week = if [ horizon.current_week, horizon.next_week ].include?(candidate_week)
                             candidate_week
    else
                             PlanningWeek.default_for_planning
    end

    household_setting = HouseholdSetting.current
    history = session.ai_chat_messages.map { |msg| { role: msg.role, content: msg.content } }
    history << {
      role: "user",
      content: "Genera ahora el menú completo para la semana #{resolved_target_week.key} (#{resolved_target_week.start_date.iso8601} a #{resolved_target_week.end_date.iso8601}) usando lo conversado."
    }

    response = client.generate_intent_response(
      system_instruction: build_intent_system_instruction(
        horizon: horizon,
        session: session,
        household_setting: household_setting
      ),
      messages: history
    )

    existing_proposed_dishes = Array(session.active_proposal&.proposed_dishes).presence || Array(session.proposed_dishes)
    processed = process_intent_response(
      response,
      horizon: horizon,
      existing_proposed_dishes: existing_proposed_dishes,
      session: session,
      household_setting: household_setting
    )
    sanitized_changes = processed[:proposed_changes]
    sanitized_dishes = merge_proposed_dishes(session.proposed_dishes, processed[:new_dishes])
    primary_week = if sanitized_changes.any?
                     PlanningWeek.new(Date.iso8601(sanitized_changes.first["date"]))
    else
                     resolved_target_week
    end
    bridged_plan = build_transitional_proposed_plan(sanitized_changes, week: primary_week)

    assistant_message = nil
    ActiveRecord::Base.transaction do
      session_attrs = {
        parameters: merged_params,
        status: "active",
        ready_to_generate: false
      }

      if sanitized_changes.any?
        session_attrs.merge!(
          phase: "proposed",
          proposed_changes: sanitized_changes,
          proposed_plan: bridged_plan,
          proposed_dishes: sanitized_dishes,
          week_start_date: primary_week.start_date
        )
      end

      assistant_message = session.ai_chat_messages.create!(
        role: "assistant",
        content: processed[:reply].presence || I18n.t("ai_chat_sessions.intent.default_proposal_reply"),
        intent: processed[:intent],
        needs_clarification: processed[:needs_clarification],
        quick_replies: processed[:quick_replies],
        proposed_changes: sanitized_changes,
        proposed_plan: bridged_plan,
        proposed_dishes: processed[:new_dishes],
        rules: processed[:rules],
        profile_suggestions: processed[:profile_suggestions]
      )

      session.update!(session_attrs)
      rule_manager.apply_turn_rules!(session: session, raw_rules: processed[:rules], horizon: horizon) if processed[:rules].any?

      if sanitized_changes.any? || processed[:new_dishes].any?
        proposal_service.upsert_from_turn!(
          session: session,
          assistant_message: assistant_message,
          intent: "plan_full_week",
          proposal_action: "create_new",
          proposed_changes: sanitized_changes,
          new_dishes: processed[:new_dishes],
          horizon: horizon
        )
      end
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

  # Returns a session from "proposed" back to "discussing",
  # clearing proposed_plan and proposed_changes while preserving shortlist and proposed_dishes.
  #
  # @param session [AiChatSession]
  # @return [AiChatSession]
  def back_to_discussion!(session)
    ensure_latest_schema_cache!
    ActiveRecord::Base.transaction do
      if (active = session.ai_chat_proposals.active.first)
        proposal_service.discard!(proposal: active)
      end
      session.update!(phase: "discussing", proposed_plan: [], proposed_changes: [])
    end
    session
  end

  # Atomically creates any included proposed_dishes (and their checked ingredients with overridden quantities)
  # and applies either date-anchored proposed_changes or transitional proposed_plan/plan_overrides
  # to MealPlan before resetting the session back to "discussing".
  #
  # @param session [AiChatSession]
  # @param dish_overrides [Hash, ActionController::Parameters, nil] Optional user overrides for checkboxes and quantities.
  # @param plan_overrides [Hash, ActionController::Parameters, nil] Optional per-day slot overrides from the editable review grid.
  # @return [Boolean] true if applied successfully.
  def apply_session_plan!(session, dish_overrides: nil, plan_overrides: nil)
    ensure_latest_schema_cache!

    if session.discussing? && session.proposed_changes.blank?
      return false if session.proposed_dishes.blank?
      return false if session_plan_violates_allergens?(
        session: session,
        dish_overrides: dish_overrides,
        plan_overrides: nil,
        allow_lunch: false,
        allow_dinner: false
      )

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

    has_changes = session.proposed_changes.present?
    return false if !has_changes && session.proposed_plan.blank? && session.proposed_dishes.blank? && plan_overrides.blank?

    params = session.effective_parameters
    allow_lunch = cast_bool(params["include_lunch"])
    allow_dinner = cast_bool(params["include_dinner"])

    return false if session_plan_violates_allergens?(
      session: session,
      dish_overrides: dish_overrides,
      plan_overrides: plan_overrides,
      allow_lunch: allow_lunch,
      allow_dinner: allow_dinner
    )

    applied = false
    ActiveRecord::Base.transaction do
      session.lock!
      created_dishes_by_name = persist_proposed_dishes!(session.proposed_dishes, dish_overrides)

      if plan_overrides.present?
        resolved_plan = resolve_plan_overrides(plan_overrides, session.proposed_plan, created_dishes_by_name)
        apply_selective_meal_plan!(
          resolved_plan,
          allow_lunch: allow_lunch,
          allow_dinner: allow_dinner,
          week: session.target_week
        )
        if has_changes
          other_week_changes = session.proposed_changes.reject do |change|
            date = PlanningWeek.parse_date(change["date"] || change[:date])
            date && session.target_week.include?(date)
          end
          apply_proposed_changes!(other_week_changes, created_dishes_by_name) if other_week_changes.any?
        end
      elsif has_changes
        apply_proposed_changes!(session.proposed_changes, created_dishes_by_name)
      elsif session.proposed_plan.present?
        resolved_plan = resolve_plan_dish_ids(session.proposed_plan, created_dishes_by_name)
        apply_selective_meal_plan!(
          resolved_plan,
          allow_lunch: allow_lunch,
          allow_dinner: allow_dinner,
          week: session.target_week
        )
      end

      if (active = session.ai_chat_proposals.active.first)
        active.update!(
          status: "applied",
          applied_at: Time.current,
          applied_summary: I18n.t("ai_chat_sessions.proposals.applied_fallback_summary")
        )
      end

      session.update!(
        status: "applied",
        phase: "discussing",
        proposed_changes: [],
        proposed_plan: [],
        proposed_dishes: [],
        shortlist: [],
        ready_to_generate: false
      )
      applied = true
    end
    applied
  rescue ActiveRecord::RecordInvalid, ActiveRecord::InvalidForeignKey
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

  # Sanitizes and enforces defense-in-depth rules on Gemini's structured intent response:
  # - Blocks proposed_changes when needs_clarification is true or intent is non-proposing.
  # - Rejects out-of-horizon or past dates server-side and returns a polite Spanish decline.
  # - Guarantees exact Spanish date echo (e.g. "Martes 15 dic") whenever proposing changes.
  # - Defaults ambiguous scope quick-reply chips when clarify_ambiguous returns none.
  #
  # @param response [Hash]
  # @param horizon [PlanningHorizon]
  # @param existing_proposed_dishes [Array<Hash>] Optional active proposal dishes for new_dish_id resolution.
  # @param session [AiChatSession, nil]
  # @param household_setting [HouseholdSetting, nil]
  # @return [Hash]
  def process_intent_response(response, horizon:, existing_proposed_dishes: [], session: nil, household_setting: nil)
    setting = household_setting || HouseholdSetting.current_or_default
    needs_clarification = cast_bool(response[:needs_clarification]) || false
    raw_intent = response[:intent].to_s.strip
    intent = if AiChatMessage::INTENTS.include?(raw_intent)
               raw_intent
    elsif needs_clarification
               "clarify_ambiguous"
    elsif Array(response[:proposed_changes]).empty?
               "ask_today"
    else
               "adjust_partial"
    end

    raw_proposal_action = response[:proposal_action].to_s.strip.downcase
    proposal_action = AiProposalService::VALID_ACTIONS.include?(raw_proposal_action) ? raw_proposal_action : nil

    reply = response[:reply].to_s.strip
    new_dishes = sanitize_proposed_dishes(response[:new_dishes])
    rules, rule_out_of_horizon = sanitize_rules(response[:rules], horizon: horizon)
    quick_replies = sanitize_quick_replies(response[:quick_replies])
    profile_suggestions = profile_suggestion_manager.sanitize_turn_suggestions(
      response[:profile_suggestions],
      session: session,
      household_setting: setting
    )

    if needs_clarification || NON_PROPOSING_INTENTS.include?(intent) || proposal_action == "keep_unchanged"
      sanitized_changes = []
      new_dishes = []
      if intent == "clarify_ambiguous" && quick_replies.empty?
        quick_replies = Array(I18n.t("ai_chat_sessions.intent.ambiguous_scope_chips"))
      end
    else
      sanitized_changes, rejected_out_of_horizon = sanitize_proposed_changes(
        response[:proposed_changes],
        horizon: horizon,
        new_dishes: new_dishes,
        existing_proposed_dishes: existing_proposed_dishes
      )

      allergen_result = AllergenGuard.new(diet_guidelines: setting.diet_guidelines).filter_proposed_turn(
        proposed_changes: sanitized_changes,
        new_dishes: new_dishes
      )
      sanitized_changes = allergen_result[:proposed_changes]
      new_dishes = allergen_result[:new_dishes]
      if allergen_result[:blocked_dishes].any?
        allergen_notice = I18n.t(
          "ai_chat_sessions.profile_suggestions.allergen_excluded_notice",
          allergens: allergen_result[:blocked_allergens].join(", ")
        )
        reply = reply.blank? ? allergen_notice : "#{reply}\n#{allergen_notice}"
      end

      if (sanitized_changes.empty? && rejected_out_of_horizon) ||
         (sanitized_changes.empty? && rules.empty? && rule_out_of_horizon)
        intent = "decline_out_of_horizon"
        new_dishes = []
        quick_replies = []
        reply = I18n.t(
          "ai_chat_sessions.intent.out_of_horizon_decline",
          max_date: horizon.format_spanish_date(horizon.end_date)
        )
      else
        if rejected_out_of_horizon || rule_out_of_horizon
          notice = I18n.t(
            "ai_chat_sessions.intent.partial_out_of_horizon_notice",
            max_date: horizon.format_spanish_date(horizon.end_date)
          )
          reply = reply.blank? ? notice : "#{reply}\n#{notice}"
        end

        session_rules = session&.active_conversation_rules
        derived_rules = derive_missing_exception_rules(
          sanitized_changes,
          existing_turn_rules: rules,
          session_rules: session_rules
        )
        rules = rules + derived_rules if derived_rules.any?

        exception_guard_result = filter_active_exception_slots(
          proposed_changes: sanitized_changes,
          new_dishes: new_dishes,
          session_rules: session_rules,
          turn_rules: rules
        )
        sanitized_changes = exception_guard_result[:proposed_changes]
        new_dishes = exception_guard_result[:new_dishes]
        if exception_guard_result[:blocked_rule_labels].any?
          exception_notice = I18n.t(
            "ai_chat_sessions.rules.exception_slot_blocked_notice",
            rules: exception_guard_result[:blocked_rule_labels].join(", ")
          )
          reply = reply.blank? ? exception_notice : "#{reply}\n#{exception_notice}"
        end
      end
    end

    if sanitized_changes.empty? && rules.empty? && rule_out_of_horizon && intent != "decline_out_of_horizon"
      intent = "decline_out_of_horizon"
      needs_clarification = false
      quick_replies = []
      reply = I18n.t(
        "ai_chat_sessions.intent.out_of_horizon_decline",
        max_date: horizon.format_spanish_date(horizon.end_date)
      )
    end

    reply = profile_save_claim_guard.sanitize(reply, profile_suggestions: profile_suggestions)
    reply = ensure_date_echo(reply, sanitized_changes) if sanitized_changes.any?
    reply = I18n.t("ai_chat_sessions.intent.default_reply") if reply.blank?

    {
      intent: intent,
      proposal_action: proposal_action,
      reply: reply,
      needs_clarification: needs_clarification,
      quick_replies: quick_replies,
      proposed_changes: sanitized_changes,
      new_dishes: new_dishes,
      rules: rules,
      profile_suggestions: profile_suggestions
    }
  end

  # Persists the user and assistant messages and updates session state atomically.
  # Preserves existing session proposals when the current turn produced no new changes.
  #
  # @param session [AiChatSession]
  # @param cleaned_message [String]
  # @param processed [Hash]
  # @param horizon [PlanningHorizon]
  # @param merged_params [Hash]
  # @param parsed_target_week [PlanningWeek, nil]
  # @return [AiChatMessage]
  def persist_intent_turn!(session:, cleaned_message:, processed:, horizon:, merged_params:, parsed_target_week:)
    sanitized_changes = processed[:proposed_changes]
    sanitized_new_dishes = processed[:new_dishes]

    assistant_message = nil
    ActiveRecord::Base.transaction do
      session_attrs = {
        parameters: merged_params,
        status: "active"
      }

      if sanitized_changes.any?
        replace_all = (processed[:intent] == "plan_full_week" || processed[:proposal_action] == "create_new")
        active_changes = if replace_all
                           sanitized_changes
        else
                           merge_proposed_changes(session.proposed_changes, sanitized_changes, horizon: horizon)
        end
        primary_week = PlanningWeek.new(Date.iso8601(active_changes.first["date"]))
        bridged_plan = build_transitional_proposed_plan(active_changes, week: primary_week)

        session_attrs[:phase] = "proposed"
        session_attrs[:proposed_changes] = active_changes
        session_attrs[:proposed_plan] = bridged_plan
        session_attrs[:proposed_dishes] = replace_all ? sanitized_new_dishes : merge_proposed_dishes(session.proposed_dishes, sanitized_new_dishes)
        session_attrs[:week_start_date] = primary_week.start_date
      else
        if parsed_target_week
          session_attrs[:week_start_date] = parsed_target_week.start_date
        elsif session.week_start_date.nil?
          session_attrs[:week_start_date] = horizon.current_week.start_date
        end
        if sanitized_new_dishes.any?
          session_attrs[:proposed_dishes] = merge_proposed_dishes(session.proposed_dishes, sanitized_new_dishes)
        end
      end

      session.update!(session_attrs)
      rule_manager.apply_turn_rules!(session: session, raw_rules: processed[:rules], horizon: horizon) if processed[:rules].any?

      session.ai_chat_messages.create!(
        role: "user",
        content: cleaned_message
      )

      msg_bridged_plan = if sanitized_changes.any?
                           build_transitional_proposed_plan(
                             sanitized_changes,
                             week: PlanningWeek.new(Date.iso8601(sanitized_changes.first["date"]))
                           )
      else
                           []
      end

      assistant_message = session.ai_chat_messages.create!(
        role: "assistant",
        content: processed[:reply],
        intent: processed[:intent],
        needs_clarification: processed[:needs_clarification],
        quick_replies: processed[:quick_replies],
        proposed_changes: sanitized_changes,
        proposed_plan: msg_bridged_plan,
        proposed_dishes: sanitized_new_dishes,
        rules: processed[:rules],
        profile_suggestions: processed[:profile_suggestions]
      )

      proposal_service.upsert_from_turn!(
        session: session,
        assistant_message: assistant_message,
        intent: processed[:intent],
        proposal_action: processed[:proposal_action],
        proposed_changes: sanitized_changes,
        new_dishes: sanitized_new_dishes,
        horizon: horizon
      )
    end

    assistant_message
  end

  # Refreshes ActiveRecord column cache if a migration added new columns while the dev server was running.
  #
  # @return [void]
  def ensure_latest_schema_cache!
    required_session_cols = %w[proposed_dishes proposed_changes week_start_date phase shortlist ready_to_generate mode pending_pantry_changes conversation_rules]
    unless (required_session_cols - AiChatSession.column_names).empty?
      AiChatSession.connection.schema_cache.clear!
      AiChatSession.reset_column_information
    end
    required_meal_plan_cols = %w[lunch_exception_kind lunch_exception_label dinner_exception_kind dinner_exception_label]
    unless (required_meal_plan_cols - MealPlan.column_names).empty?
      MealPlan.connection.schema_cache.clear!
      MealPlan.reset_column_information
    end
    required_message_cols = %w[proposed_dishes intent needs_clarification quick_replies proposed_changes rules profile_suggestions]
    unless (required_message_cols - AiChatMessage.column_names).empty?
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

  # Lazily instantiates the AiProposalService used to manage living proposals.
  #
  # @return [AiProposalService]
  def proposal_service
    @proposal_service ||= AiProposalService.new
  end

  # Lazily instantiates the ConversationRuleManager used to persist chat rules and exceptions.
  #
  # @return [ConversationRuleManager]
  def rule_manager
    @rule_manager ||= ConversationRuleManager.new
  end

  # Lazily instantiates the ProfileSuggestionManager used to sanitize diet profile suggestions.
  #
  # @return [ProfileSuggestionManager]
  def profile_suggestion_manager
    @profile_suggestion_manager ||= ProfileSuggestionManager.new
  end

  # Lazily instantiates the ProfileSaveClaimGuard used to strip false diet-profile save claims.
  #
  # @return [ProfileSaveClaimGuard]
  def profile_save_claim_guard
    @profile_save_claim_guard ||= ProfileSaveClaimGuard.new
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

  # Shared context block (household diet profile, catalog, ingredients, pantry, recent weeks).
  #
  # @param horizon [PlanningHorizon]
  # @param household_setting [HouseholdSetting, nil]
  # @return [Hash]
  def build_shared_context(horizon:, household_setting: nil)
    household_setting ||= HouseholdSetting.current
    allergen_guard = AllergenGuard.new(diet_guidelines: household_setting.diet_guidelines)
    catalog_dishes = if allergen_guard.allergens?
                       allergen_guard.filter_dishes(Dish.includes(dish_ingredients: :ingredient).order(:name).to_a)
    else
                       Dish.order(:name).to_a
    end
    catalog = catalog_dishes.map do |d|
      { id: d.id, name: d.name, categories: d.effective_categories }
    end
    all_ingredients = Ingredient.order(:name).to_a
    ingredients = all_ingredients.map { |i| { name: i.name, supermarket_section: i.supermarket_section } }
    recent_weeks = MealPlan.recent_weeks_summary(before: horizon.current_week, count: 2)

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

    {
      catalog: catalog,
      ingredients: ingredients,
      recent_weeks: recent_weeks,
      pantry_inventory: pantry_inventory,
      ad_hoc_pantry_items: ad_hoc_pantry_items,
      household_profile: household_profile_lines.join("\n")
    }
  end

  # Constructs the unified intent-driven system instruction with deterministic 2-week horizon
  # calendar, nearest-upcoming weekday lookup, today/horizon schedules, pantry, and diet profile.
  #
  # @param horizon [PlanningHorizon]
  # @param session [AiChatSession]
  # @param household_setting [HouseholdSetting, nil]
  # @return [String]
  def build_intent_system_instruction(horizon:, session:, household_setting: nil)
    ctx = build_shared_context(horizon: horizon, household_setting: household_setting)
    horizon_plans = MealPlan.includes(:lunch_dish, :dinner_dish)
                            .where(date: horizon.start_date..horizon.end_date)
                            .order(:date)
                            .to_a
    today_plan = horizon_plans.find { |mp| mp.date == horizon.today }
    today_schedule = {
      date: horizon.today.iso8601,
      spanish_label: horizon.format_spanish_date(horizon.today),
      lunch: today_plan&.lunch_dish&.name,
      lunch_exception: today_plan&.slot_exception_label("lunch"),
      dinner: today_plan&.dinner_dish&.name,
      dinner_exception: today_plan&.slot_exception_label("dinner")
    }
    horizon_schedule = horizon_plans.map do |mp|
      {
        date: mp.date.iso8601,
        spanish_label: horizon.format_spanish_date(mp.date),
        lunch_dish_id: mp.lunch_dish_id,
        lunch_dish_name: mp.lunch_dish&.name,
        lunch_exception_kind: mp.lunch_exception_kind,
        lunch_exception_label: mp.slot_exception_label("lunch"),
        dinner_dish_id: mp.dinner_dish_id,
        dinner_dish_name: mp.dinner_dish&.name,
        dinner_exception_kind: mp.dinner_exception_kind,
        dinner_exception_label: mp.slot_exception_label("dinner")
      }
    end
    active_conversation_rules = session.active_conversation_rules

    active_proposal = session.active_proposal
    active_proposal_payload = if active_proposal
                                {
                                  proposed_changes: Array(active_proposal.proposed_changes),
                                  proposed_dishes: Array(active_proposal.proposed_dishes)
                                }
    else
                                {
                                  proposed_changes: Array(session.proposed_changes),
                                  proposed_dishes: Array(session.proposed_dishes)
                                }
    end

    <<~PROMPT
      You are the DailyMeals AI Culinary Assistant. Infer the owner's intent directly from natural Spanish text without requiring parameter panels.
      Always write your `reply` in friendly, concise Spanish.
      Allowed dish `categories` values: #{Dish::CATEGORIES.join(', ')} (a dish can have MULTIPLE categories, e.g. ["Lunch", "Dinner"]).
      Allowed ingredient `supermarket_section` values: #{Ingredient::SECTIONS.join(', ')}.

      HOUSEHOLD_DIET_PROFILE:
      #{ctx[:household_profile]}

      STRICT 2-WEEK PLANNING HORIZON (America/Caracas, UTC-4):
      - CURRENT_DATE_CARACAS: #{horizon.today.iso8601} (#{horizon.format_spanish_date(horizon.today)})
      - Plannable range: #{horizon.start_date.iso8601} (#{horizon.format_spanish_date(horizon.start_date)}) through #{horizon.end_date.iso8601} (#{horizon.format_spanish_date(horizon.end_date)}).
      - Resolve everyday Spanish date expressions ("hoy", "mañana", "el martes", "el próximo martes") strictly using HORIZON_CALENDAR and NEAREST_UPCOMING_WEEKDAYS below — never do mental calendar math.
      - ALWAYS echo back the exact resolved Spanish date label (e.g. "Martes 15 dic") in `reply` whenever acting on or asking about a date.
      - If the owner requests any date beyond #{horizon.end_date.iso8601} (#{horizon.format_spanish_date(horizon.end_date)}) or in the past, set `intent: "decline_out_of_horizon"`, politely decline in Spanish, and return `proposed_changes: []`.

      SUPPORTED INTENTS:
      1. `ask_today`: The owner asks what to cook today (e.g. "¿Qué cocino hoy?"). Suggest 2-3 practical options in `reply` and `quick_replies` based on TODAY_SCHEDULE, PANTRY_INVENTORY, AD_HOC_PANTRY_AND_LEFTOVERS, and RECENT_WEEKS. Set `proposed_changes: []` and `needs_clarification: false`.
      2. `plan_slot`: The owner wants to schedule a specific slot/day (e.g. "Hamburguesas el próximo martes"). If the slot (`lunch` vs `dinner`) is missing, set `needs_clarification: true`, ask naturally ("¿Almuerzo o cena?") echoing the exact Spanish date (e.g. "Martes 15 dic"), set `quick_replies: ["Almuerzo", "Cena"]`, and return `proposed_changes: []`. Once both date and slot are known, emit ONLY that date+slot in `proposed_changes`.
      3. `adjust_partial`: The owner wants to tweak specific days or slots. Emit ONLY the targeted dates/slots in `proposed_changes` (never overwrite untouched days/slots).
      4. `plan_full_week`: The owner wants to plan a full week. If important details (exceptions/weekend) are unclear, ask 1-2 brief questions with `needs_clarification: true`, `quick_replies`, and `proposed_changes: []`; otherwise emit the full-week `proposed_changes` within the horizon.
      5. `clarify_ambiguous`: The request is ambiguous (e.g. "Haz el menú"). Set `needs_clarification: true`, `proposed_changes: []`, and offer `quick_replies: ["Solo hoy", "Mañana", "Lo que queda de semana", "Semana completa"]`.
      6. `decline_out_of_horizon`: Any request targeting dates outside HORIZON_CALENDAR. Politely decline in Spanish with `proposed_changes: []`.

      DISH & PANTRY RULES:
      - Check DISH_CATALOG first: if a dish exists, set `dish_id` to its integer `id` and `new_dish_name` to null.
      - If a dish is NOT in DISH_CATALOG, define it in `new_dishes` (Spanish `name`, `categories`, single-serving `ingredients` reusing exact names from EXISTING_INGREDIENTS) and reference its exact `name` in `new_dish_name` with `dish_id: null`.
      - Use RECENT_WEEKS (`lunch_cooked` / `dinner_cooked`) to avoid repeating recently cooked dishes (`true`) while reusing skipped (`false`) dishes when helpful.
      - Prioritize fresh leftovers (`AD_HOC_PANTRY_AND_LEFTOVERS` with `stale: false`) early in the week and warn before relying on `stale: true` items. Never add ad-hoc leftovers as reusable catalog ingredients in `new_dishes`.
      - Capture any explicit dietary/planning preferences mentioned by the owner in `rules` (`scope: "temporary"` or `"permanent"`).

      CONVERSATION RULES & EXCEPTIONS (respect ACTIVE_CONVERSATION_RULES on EVERY turn):
      - MANDATORY PAIRING for day/slot exceptions (e.g. "el jueves comemos fuera", "el viernes pedimos pizza para cenar", even when combined with dish requests or allergy/preference statements in the same message):
        1. ALWAYS emit a matching `day_exception` entry in `rules` with `action: "add"`, `kind: "day_exception"`, `date` (YYYY-MM-DD in HORIZON_CALENDAR), `slot` ("all_day", "lunch", or "dinner"), `exception_kind` ("eating_out", "delivery", or "other"), short Spanish `label` (e.g. "Fuera de casa", "Pedido · Pizza"), and `text`. NEVER return `rules: []` when `proposed_changes` contains an `entry_type: "exception"` row.
        2. Emit the affected slot(s) in `proposed_changes` with `entry_type: "exception"`, `exception_kind`, `exception_label`, `dish_id: null`, `new_dish_name: null` (NEVER assign a cooked dish to an exception slot).
      - Respect EVERY active `day_exception` in ACTIVE_CONVERSATION_RULES on later turns: NEVER propose a cooked dish on a date/slot covered by an active `day_exception` unless the owner explicitly asks to remove or undo that exception (in which case emit `action: "remove"` with its `rule_id`).
      - Week-wide constraints (e.g. "esta semana sin cerdo", "sin mariscos esta semana"):
        1. Emit in `rules` with `action: "add"`, `kind: "week_constraint"`, short Spanish `label` (e.g. "Sin cerdo"), and `text`.
        2. Strictly respect every active `week_constraint` in ACTIVE_CONVERSATION_RULES across all initial and refined proposals.
      - Removing rules via chat (e.g. "mejor sí comemos en casa el jueves", "quita la regla de sin cerdo"):
        1. Emit in `rules` with `action: "remove"`, `rule_id` matching the rule's `id` in ACTIVE_CONVERSATION_RULES, and concise `text`.
        2. Stop applying the removed rule immediately in your response and proposals.

      DIET PROFILE SUGGESTIONS & STRICT ALLERGY RULES:
      - STRICTLY respect EVERY allergy (`Alergia:`), dislike (`No nos gusta:`), and preparation preference (`Preparación:`) in HOUSEHOLD_DIET_PROFILE.
      - Allergies are ABSOLUTE rules: NEVER propose or mention any dish (from DISH_CATALOG or `new_dishes`) containing a saved allergen.
      - When the owner states a LASTING household preference in chat, emit it in `profile_suggestions` (WITHOUT prefix in `text`):
        - `kind: "allergy"` for allergies (e.g. "soy alérgico al camarón" -> `{ kind: "allergy", text: "camarón" }`).
        - `kind: "dislike"` for lasting dislikes (e.g. "no me gusta el pollo con huesos" -> `{ kind: "dislike", text: "pollo con huesos" }`).
        - `kind: "preparation"` for preferred cooking/preparation styles (e.g. "el pescado solo al horno o frito" -> `{ kind: "preparation", text: "el pescado solo al horno o frito" }`).
      - CRITICAL: Emitting `profile_suggestions` does NOT save anything to HOUSEHOLD_DIET_PROFILE. Nothing is written until the owner explicitly taps "Sí, guardar" (and confirms allergies) in the suggestion card below your message.
      - NEVER write in `reply` that you saved, added, recorded, or stored an allergy, dislike, or preparation preference in the profile (e.g. NEVER say "He guardado la alergia...", "Guardé...", "Agregué a tu perfil...", "Registré en tu perfil...").
      - Instead, ONLY state that you detected the preference and left it ready to confirm in the card below (e.g. "Detecté la alergia al camarón; confírmala en la tarjeta de abajo para guardarla en tu perfil.").
      - NEVER emit one-off or temporary situations (e.g. "hoy no tengo papas", "esta semana sin cerdo") in `profile_suggestions`.
      - NEVER re-emit a preference that is already in HOUSEHOLD_DIET_PROFILE or was already offered in this conversation.

      IN-PLACE REFINEMENT RULES (when ACTIVE_PROPOSAL has rows or new dishes):
      - There is ALWAYS at most ONE active proposal. When the owner asks for an adjustment, edit the existing proposal in place instead of adding extra dishes or creating a second proposal.
      - Rule 1 (Catalog dish + minor ingredient missing, e.g. "no tengo pimentón"): do NOT change the dish and do NOT edit its recipe. Set `proposal_action: "keep_unchanged"`, `proposed_changes: []`, `new_dishes: []`, and briefly acknowledge in Spanish (e.g. "Dale, va sin pimentón.").
      - Rule 2 (Catalog dish + main ingredient missing — ingredient in the dish name, main protein, or base like rice/potatoes/pasta): set `proposal_action: "refine_in_place"`, replace the dish in that SAME row (`change_id`, `date`, `slot`), and state the swap in one concise Spanish line.
      - Rule 3 (New dish still proposed in ACTIVE_PROPOSAL.proposed_dishes, e.g. "no me gusta el jengibre"): set `proposal_action: "refine_in_place"`, return the updated dish in `new_dishes` preserving its `id` (e.g. "new_1") with adjusted ingredients and/or renamed `name` in place.
      - Rule 4 (Catalog immutability): NEVER edit existing catalog dish recipes from chat (only in Configuración → Platos). Never emit an existing catalog dish inside `new_dishes`.

      HORIZON_CALENDAR (JSON):
      #{horizon.calendar_entries.to_json}

      NEAREST_UPCOMING_WEEKDAYS (JSON):
      #{horizon.nearest_upcoming_weekdays.to_json}

      TODAY_SCHEDULE (JSON):
      #{today_schedule.to_json}

      HORIZON_SCHEDULE (JSON):
      #{horizon_schedule.to_json}

      ACTIVE_PROPOSAL (JSON):
      #{active_proposal_payload.to_json}

      ACTIVE_PROPOSED_CHANGES (JSON):
      #{active_proposal_payload[:proposed_changes].to_json}

      ACTIVE_CONVERSATION_RULES (JSON):
      #{active_conversation_rules.to_json}

      PANTRY_INVENTORY (JSON):
      #{ctx[:pantry_inventory].to_json}

      AD_HOC_PANTRY_AND_LEFTOVERS (JSON):
      #{ctx[:ad_hoc_pantry_items].to_json}

      DISH_CATALOG (JSON):
      #{ctx[:catalog].to_json}

      EXISTING_INGREDIENTS (JSON):
      #{ctx[:ingredients].to_json}

      RECENT_WEEKS (JSON):
      #{ctx[:recent_weeks].to_json}
    PROMPT
  end

  # Sanitizes date-anchored proposed_changes, validating horizon bounds, slot enum, and dish references.
  # Assigns deterministic `chg-YYYY-MM-DD-slot` IDs and deduplicates by [date, slot].
  #
  # @param raw_changes [Array<Hash>]
  # @param horizon [PlanningHorizon]
  # @param new_dishes [Array<Hash>]
  # @param existing_proposed_dishes [Array<Hash>]
  # @return [Array(Array<Hash>, Boolean)] Tuple of [sanitized_changes, any_rejected_out_of_horizon].
  def sanitize_proposed_changes(raw_changes, horizon:, new_dishes: [], existing_proposed_dishes: [])
    return [ [], false ] unless raw_changes.is_a?(Array) && raw_changes.any?

    dish_rows = Dish.pluck(:id, :name)
    dishes_by_id = dish_rows.to_h
    dishes_by_downcase = dish_rows.each_with_object({}) { |(id, name), map| map[name.downcase] = id }
    new_dish_names_by_downcase = {}
    new_dish_names_by_id = {}
    (Array(existing_proposed_dishes) + Array(new_dishes)).each do |dish|
      next unless dish.is_a?(Hash)

      name = (dish["name"] || dish[:name]).to_s.strip
      next if name.blank?

      new_dish_names_by_downcase[name.downcase] = name
      dish_id_key = (dish["id"] || dish[:id]).to_s.strip.presence
      new_dish_names_by_id[dish_id_key] = name if dish_id_key
    end

    rejected_out_of_horizon = false
    by_key = {}

    raw_changes.each do |entry|
      next unless entry.is_a?(Hash)

      parsed_date = PlanningWeek.parse_date(entry["date"] || entry[:date])
      next unless parsed_date

      unless horizon.include?(parsed_date)
        rejected_out_of_horizon = true
        next
      end

      slot = (entry["slot"] || entry[:slot]).to_s.strip.downcase
      next unless VALID_SLOTS.include?(slot)

      iso_date = parsed_date.iso8601
      change_id = "chg-#{iso_date}-#{slot}"
      raw_entry_type = (entry["entry_type"] || entry[:entry_type]).to_s.strip.downcase
      raw_exception_kind = (entry["exception_kind"] || entry[:exception_kind]).to_s.strip.downcase

      if raw_entry_type == "exception" || MealPlan::EXCEPTION_KINDS.include?(raw_exception_kind)
        exc_kind = MealPlan::EXCEPTION_KINDS.include?(raw_exception_kind) ? raw_exception_kind : "eating_out"
        exc_label = (entry["exception_label"] || entry[:exception_label]).to_s.strip
                      .truncate(MealPlan::MAX_EXCEPTION_LABEL_LENGTH, omission: "").presence ||
                    MealPlan.default_exception_label(exc_kind)

        by_key[change_id] = {
          "change_id" => change_id,
          "date" => iso_date,
          "day" => parsed_date.strftime("%A"),
          "date_label" => horizon.format_spanish_date(parsed_date),
          "slot" => slot,
          "entry_type" => "exception",
          "exception_kind" => exc_kind,
          "exception_label" => exc_label,
          "dish_id" => nil,
          "dish_name" => exc_label,
          "new_dish_id" => nil,
          "new_dish_name" => nil
        }
        next
      end

      raw_dish_id = entry["dish_id"] || entry[:dish_id]
      dish_id = raw_dish_id.present? && dishes_by_id.key?(raw_dish_id.to_i) ? raw_dish_id.to_i : nil
      raw_new_dish_id = (entry["new_dish_id"] || entry[:new_dish_id]).to_s.strip.presence
      raw_new_name = (entry["new_dish_name"] || entry[:new_dish_name]).to_s.strip.presence
      if dish_id.nil? && raw_new_name.nil? && raw_new_dish_id
        raw_new_name = new_dish_names_by_id[raw_new_dish_id]
      end
      if dish_id.nil? && raw_new_name && dishes_by_downcase.key?(raw_new_name.downcase)
        dish_id = dishes_by_downcase[raw_new_name.downcase]
        raw_new_name = nil
      end
      new_dish_name = dish_id.nil? && raw_new_name ? (new_dish_names_by_downcase[raw_new_name.downcase] || raw_new_name) : nil
      next if dish_id.nil? && new_dish_name.nil?

      by_key[change_id] = {
        "change_id" => change_id,
        "date" => iso_date,
        "day" => parsed_date.strftime("%A"),
        "date_label" => horizon.format_spanish_date(parsed_date),
        "slot" => slot,
        "entry_type" => "dish",
        "exception_kind" => nil,
        "exception_label" => nil,
        "dish_id" => dish_id,
        "dish_name" => dish_id ? dishes_by_id[dish_id] : new_dish_name,
        "new_dish_id" => dish_id ? nil : raw_new_dish_id,
        "new_dish_name" => new_dish_name
      }
    end

    sorted = by_key.values.sort_by { |c| [ c["date"], c["slot"] == "lunch" ? 0 : 1 ] }
    [ sorted, rejected_out_of_horizon ]
  end

  # Merges newly proposed slot changes into existing in-horizon proposed_changes by change_id.
  #
  # @param existing_changes [Array<Hash>]
  # @param new_changes [Array<Hash>]
  # @param horizon [PlanningHorizon]
  # @return [Array<Hash>]
  def merge_proposed_changes(existing_changes, new_changes, horizon:)
    merged = {}
    Array(existing_changes).each do |change|
      next unless change.is_a?(Hash)

      date = PlanningWeek.parse_date(change["date"] || change[:date])
      next unless date && horizon.include?(date)

      key = (change["change_id"] || change[:change_id]).to_s
      merged[key] = change.stringify_keys if key.present?
    end

    Array(new_changes).each do |change|
      merged[change["change_id"]] = change
    end

    merged.values.sort_by { |c| [ c["date"], c["slot"] == "lunch" ? 0 : 1 ] }
  end

  # Ensures the Spanish reply echoes every exact resolved date label (e.g. "Martes 15 dic")
  # present in proposed_changes so the owner can immediately catch any date mismatch.
  #
  # @param reply [String]
  # @param proposed_changes [Array<Hash>]
  # @return [String]
  def ensure_date_echo(reply, proposed_changes)
    labels = Array(proposed_changes).filter_map { |c| c["date_label"].presence }.uniq
    return reply if labels.empty?

    downcased_reply = reply.downcase
    missing_labels = labels.reject { |label| downcased_reply.include?(label.downcase) }
    return reply if missing_labels.empty?

    suffix = I18n.t("ai_chat_sessions.intent.date_echo_suffix", dates: missing_labels.join(", "))
    reply.blank? ? suffix : "#{reply}\n#{suffix}"
  end

  # Sanitizes quick-reply chip labels (trimmed, unique, capped at MAX_QUICK_REPLIES).
  #
  # @param raw_replies [Array<String>]
  # @return [Array<String>]
  def sanitize_quick_replies(raw_replies)
    Array(raw_replies)
      .map { |item| item.to_s.strip.truncate(MAX_QUICK_REPLY_LENGTH, omission: "") }
      .reject(&:blank?)
      .uniq
      .first(MAX_QUICK_REPLIES)
  end

  # Sanitizes extracted temporary/permanent rules, day exceptions, week constraints, and rule removals.
  # Enforces the 2-week Caracas horizon, enum bounds, and length limits on day_exception rules so
  # ai_chat_messages.rules stays strictly aligned with ConversationRuleManager.
  #
  # @param raw_rules [Array<Hash>]
  # @param horizon [PlanningHorizon]
  # @return [Array(Array<Hash>, Boolean)] Tuple of [sanitized_rules, any_day_exception_out_of_horizon].
  def sanitize_rules(raw_rules, horizon:)
    return [ [], false ] unless raw_rules.is_a?(Array)

    rejected_out_of_horizon = false

    sanitized_rules = raw_rules.filter_map do |rule|
      next unless rule.is_a?(Hash)

      r = rule.stringify_keys
      action = r["action"].to_s.strip.downcase
      rule_id = r["rule_id"].to_s.strip.presence
      text = r["text"].to_s.strip.truncate(ConversationRuleManager::MAX_TEXT_LENGTH, omission: "")
      label = r["label"].to_s.strip.truncate(ConversationRuleManager::MAX_LABEL_LENGTH, omission: "")

      if action == "remove" && rule_id
        next({ "action" => "remove", "rule_id" => rule_id, "text" => text.presence || rule_id })
      end

      kind = r["kind"].to_s.strip.downcase
      scope = r["scope"].to_s.strip.downcase
      valid_kind = ConversationRuleManager::RULE_KINDS.include?(kind)
      valid_scope = VALID_RULE_SCOPES.include?(scope)
      next unless (valid_kind || valid_scope) && (text.present? || label.present?)

      if kind == "day_exception" || (!valid_kind && scope != "permanent" && r["date"].present? && r["exception_kind"].present?)
        parsed_date = PlanningWeek.parse_date(r["date"])
        next unless parsed_date

        unless horizon.include?(parsed_date)
          rejected_out_of_horizon = true
          next
        end

        raw_slot = r["slot"].to_s.strip.downcase
        slot = ConversationRuleManager::EXCEPTION_SLOTS.include?(raw_slot) ? raw_slot : "all_day"
        raw_exc_kind = r["exception_kind"].to_s.strip.downcase
        exc_kind = MealPlan::EXCEPTION_KINDS.include?(raw_exc_kind) ? raw_exc_kind : "eating_out"
        normalized_label = label.presence || MealPlan.default_exception_label(exc_kind)

        next({
          "action" => "add",
          "kind" => "day_exception",
          "date" => parsed_date.iso8601,
          "slot" => slot,
          "exception_kind" => exc_kind,
          "label" => normalized_label,
          "text" => text.presence || normalized_label
        })
      end

      sanitized = { "text" => text.presence || label }
      sanitized["action"] = "add" if action == "add" || valid_kind
      sanitized["kind"] = kind if valid_kind
      sanitized["scope"] = scope if valid_scope
      sanitized["label"] = label if label.present?
      sanitized
    end.uniq

    [ sanitized_rules, rejected_out_of_horizon ]
  end

  # Computes the effective active `day_exception` rules after applying `turn_rules` onto
  # `session_rules`, mirroring ConversationRuleManager's removal and superseding semantics
  # (adding a per-slot exception supersedes an existing `all_day` rule on the same date,
  # and adding `all_day` supersedes per-slot rules on the same date).
  #
  # @param session_rules [Array<Hash>, nil]
  # @param turn_rules [Array<Hash>]
  # @return [Array<Hash>] Effective active `day_exception` rule hashes.
  def effective_day_exception_rules(session_rules:, turn_rules:)
    rules_by_id = {}
    Array(session_rules).each do |r|
      next unless r.is_a?(Hash) && r["kind"] == "day_exception"

      rule_id = r["id"].to_s.presence || "rule-exc-#{r['date']}-#{r['slot']}"
      rules_by_id[rule_id] = r
    end

    Array(turn_rules).each do |r|
      next unless r.is_a?(Hash)

      if r["action"] == "remove"
        rules_by_id.delete(r["rule_id"].to_s)
        next
      end

      next unless r["kind"] == "day_exception"

      date = r["date"].to_s
      slot = r["slot"].to_s
      next if date.blank? || slot.blank?

      if slot == "all_day"
        rules_by_id.delete("rule-exc-#{date}-lunch")
        rules_by_id.delete("rule-exc-#{date}-dinner")
      else
        rules_by_id.delete("rule-exc-#{date}-all_day")
      end

      rules_by_id["rule-exc-#{date}-#{slot}"] = r
    end

    rules_by_id.values
  end

  # Derives missing `day_exception` conversation rules from exception rows in `proposed_changes`
  # when Gemini omits them (e.g. mixed dish + exception prompts returning `rules: []`).
  # Skips slots already covered by Gemini's rules or surviving active session rules (without
  # downgrading an identical `all_day` rule) and slots explicitly removed in the same turn.
  # Collapses matching lunch + dinner exceptions on the same date into a single `all_day` rule.
  #
  # @param proposed_changes [Array<Hash>] Sanitized date-anchored slot changes.
  # @param existing_turn_rules [Array<Hash>] Sanitized rules emitted by Gemini in this turn.
  # @param session_rules [Array<Hash>, nil] Active conversation rules currently persisted on the session.
  # @return [Array<Hash>] Additional normalized `day_exception` rule hashes to append.
  def derive_missing_exception_rules(proposed_changes, existing_turn_rules:, session_rules:)
    exception_rows = Array(proposed_changes).select { |c| c.is_a?(Hash) && c["entry_type"] == "exception" }
    return [] if exception_rows.empty?

    removed_ids = Array(existing_turn_rules)
                    .select { |r| r.is_a?(Hash) && r["action"] == "remove" }
                    .map { |r| r["rule_id"].to_s }
                    .to_set
    turn_day_exceptions = Array(existing_turn_rules).select do |r|
      r.is_a?(Hash) && r["action"] != "remove" && r["kind"] == "day_exception"
    end
    surviving_session_exceptions = effective_day_exception_rules(
      session_rules: session_rules,
      turn_rules: existing_turn_rules
    ).reject { |r| turn_day_exceptions.any? { |t| t.equal?(r) } }

    row_covered = lambda do |row, include_all_day_session:|
      date = row["date"]
      slot = row["slot"]
      exc_kind = row["exception_kind"]
      exc_label_down = row["exception_label"].to_s.strip.downcase

      removed_in_turn = removed_ids.include?("rule-exc-#{date}-#{slot}") ||
                        removed_ids.include?("rule-exc-#{date}-all_day")
      covered_by_turn = turn_day_exceptions.any? do |r|
        r["date"] == date && (r["slot"] == slot || r["slot"] == "all_day")
      end
      covered_by_session = surviving_session_exceptions.any? do |r|
        next false if !include_all_day_session && r["slot"] == "all_day"

        r["date"] == date &&
          (r["slot"] == slot || r["slot"] == "all_day") &&
          r["exception_kind"] == exc_kind &&
          r["label"].to_s.strip.downcase == exc_label_down
      end

      removed_in_turn || covered_by_turn || covered_by_session
    end

    uncovered_rows = exception_rows.reject { |row| row_covered.call(row, include_all_day_session: true) }
    return [] if uncovered_rows.empty?

    # If deriving a per-slot exception on a date will supersede a surviving `all_day` session rule
    # (via ConversationRuleManager#prune_conflicting_day_exceptions!), sibling exception rows on
    # that date are no longer protected by `all_day` and must also be derived.
    superseding_dates = uncovered_rows.map { |r| r["date"] }.to_set
    if surviving_session_exceptions.any? { |r| r["slot"] == "all_day" && superseding_dates.include?(r["date"]) }
      uncovered_rows = exception_rows.reject do |row|
        row_covered.call(row, include_all_day_session: !superseding_dates.include?(row["date"]))
      end
    end

    uncovered_rows.group_by { |row| row["date"] }.flat_map do |date, rows|
      lunch_row = rows.find { |r| r["slot"] == "lunch" }
      dinner_row = rows.find { |r| r["slot"] == "dinner" }

      if lunch_row && dinner_row &&
         lunch_row["exception_kind"] == dinner_row["exception_kind"] &&
         lunch_row["exception_label"].to_s.strip.downcase == dinner_row["exception_label"].to_s.strip.downcase
        [ build_derived_day_exception_rule(lunch_row, date: date, slot: "all_day") ]
      else
        rows.map { |row| build_derived_day_exception_rule(row, date: date, slot: row["slot"]) }
      end
    end
  end

  # Builds a normalized `day_exception` rule hash from a sanitized exception row.
  #
  # @param row [Hash]
  # @param date [String] ISO-8601 date.
  # @param slot [String] "all_day", "lunch", or "dinner".
  # @return [Hash]
  def build_derived_day_exception_rule(row, date:, slot:)
    exc_kind = row["exception_kind"]
    exc_label = row["exception_label"].to_s.strip.presence || MealPlan.default_exception_label(exc_kind)
    date_label = row["date_label"].to_s.strip
    text = (date_label.present? ? "#{date_label} · #{exc_label}" : exc_label)
             .truncate(ConversationRuleManager::MAX_TEXT_LENGTH, omission: "")

    {
      "action" => "add",
      "kind" => "day_exception",
      "date" => date,
      "slot" => slot,
      "exception_kind" => exc_kind,
      "label" => exc_label,
      "text" => text
    }
  end

  # Deterministically strips proposed dish rows targeting any date/slot covered by an effective
  # active `day_exception` rule (mirroring ConversationRuleManager's removal and superseding
  # semantics), pruning only newly proposed dishes orphaned by a blocked slot.
  #
  # @param proposed_changes [Array<Hash>]
  # @param new_dishes [Array<Hash>]
  # @param session_rules [Array<Hash>, nil]
  # @param turn_rules [Array<Hash>]
  # @return [Hash] Hash with :proposed_changes, :new_dishes, and :blocked_rule_labels.
  def filter_active_exception_slots(proposed_changes:, new_dishes:, session_rules:, turn_rules:)
    return { proposed_changes: proposed_changes, new_dishes: new_dishes, blocked_rule_labels: [] } if proposed_changes.empty?

    effective_exceptions = effective_day_exception_rules(
      session_rules: session_rules,
      turn_rules: turn_rules
    )
    return { proposed_changes: proposed_changes, new_dishes: new_dishes, blocked_rule_labels: [] } if effective_exceptions.empty?

    kept_changes = []
    blocked_changes = []
    blocked_rule_labels = []

    proposed_changes.each do |change|
      if change["entry_type"] == "exception"
        kept_changes << change
        next
      end

      matching_rule = effective_exceptions.find do |rule|
        rule["date"] == change["date"] && (rule["slot"] == "all_day" || rule["slot"] == change["slot"])
      end

      if matching_rule
        blocked_changes << change
        blocked_rule_labels << ConversationRuleManager.chip_label(matching_rule)
      else
        kept_changes << change
      end
    end

    return { proposed_changes: kept_changes, new_dishes: new_dishes, blocked_rule_labels: [] } if blocked_rule_labels.empty?

    blocked_ids = blocked_changes.filter_map { |c| c["new_dish_id"].to_s.strip.presence }.to_set
    blocked_names = blocked_changes.filter_map { |c| c["new_dish_name"].to_s.strip.downcase.presence }.to_set
    kept_ids = kept_changes.filter_map { |c| c["new_dish_id"].to_s.strip.presence }.to_set
    kept_names = kept_changes.filter_map { |c| c["new_dish_name"].to_s.strip.downcase.presence }.to_set

    kept_new_dishes = Array(new_dishes).reject do |dish|
      next false unless dish.is_a?(Hash)

      dish_id = dish["id"].to_s.strip.presence
      dish_name = dish["name"].to_s.strip.downcase
      referenced_by_blocked = (dish_id && blocked_ids.include?(dish_id)) || blocked_names.include?(dish_name)
      still_referenced_by_kept = (dish_id && kept_ids.include?(dish_id)) || kept_names.include?(dish_name)
      referenced_by_blocked && !still_referenced_by_kept
    end

    {
      proposed_changes: kept_changes,
      new_dishes: kept_new_dishes,
      blocked_rule_labels: blocked_rule_labels.uniq
    }
  end

  # Builds a transitional weekday-keyed proposed_plan array for a given week from date-anchored
  # proposed_changes so the existing _workspace.html.erb review grid continues functioning until Slice D.
  #
  # @param proposed_changes [Array<Hash>]
  # @param week [PlanningWeek]
  # @return [Array<Hash>]
  def build_transitional_proposed_plan(proposed_changes, week:)
    by_day = {}
    Array(proposed_changes).each do |change|
      date = PlanningWeek.parse_date(change["date"])
      next unless date && week.include?(date)

      day = date.strftime("%A")
      entry = by_day[day] ||= { "day" => day, "lunch_dish_id" => nil, "dinner_dish_id" => nil }
      if change["slot"] == "lunch"
        entry["lunch_dish_id"] = change["dish_id"] if change["dish_id"].present?
        entry["lunch_new_dish_name"] = change["new_dish_name"] if change["new_dish_name"].present?
      elsif change["slot"] == "dinner"
        entry["dinner_dish_id"] = change["dish_id"] if change["dish_id"].present?
        entry["dinner_new_dish_name"] = change["new_dish_name"] if change["new_dish_name"].present?
      end
    end

    MealPlan::DAYS_OF_WEEK.filter_map { |day| by_day[day] }
  end

  # Applies date-anchored proposed_changes directly to MealPlan, touching ONLY the targeted
  # date and slot (lunch or dinner) while leaving all other days and slots completely untouched.
  #
  # @param proposed_changes [Array<Hash>]
  # @param created_dishes_by_name [Hash<String, Integer>]
  # @return [void]
  def apply_proposed_changes!(proposed_changes, created_dishes_by_name)
    dish_rows = Dish.pluck(:id, :name)
    valid_dish_ids = dish_rows.map(&:first).to_set
    valid_dish_ids.merge(created_dishes_by_name.values)
    by_name = dish_rows.each_with_object({}) { |(id, name), h| h[name.downcase] = id }

    resolved_changes = Array(proposed_changes).filter_map do |change|
      next unless change.is_a?(Hash)

      date = PlanningWeek.parse_date(change["date"] || change[:date])
      slot = (change["slot"] || change[:slot]).to_s.strip.downcase
      next unless date && VALID_SLOTS.include?(slot)

      if (change["entry_type"] || change[:entry_type]).to_s == "exception" || (change["exception_kind"] || change[:exception_kind]).present?
        exc_kind = (change["exception_kind"] || change[:exception_kind]).to_s.strip.downcase
        exc_label = (change["exception_label"] || change[:exception_label]).to_s.strip.presence
        next [ date, slot, :exception, exc_kind, exc_label ]
      end

      raw_dish_id = change["dish_id"] || change[:dish_id]
      dish_id = raw_dish_id.present? && valid_dish_ids.include?(raw_dish_id.to_i) ? raw_dish_id.to_i : nil
      new_name = (change["new_dish_name"] || change[:new_dish_name]).to_s.strip
      if dish_id.nil? && new_name.present?
        dish_id = created_dishes_by_name[new_name.downcase] || by_name[new_name.downcase]
      end
      next if dish_id.blank?

      [ date, slot, :dish, dish_id, nil ]
    end
    return if resolved_changes.empty?

    target_dates = resolved_changes.map(&:first).uniq
    plans_by_date = MealPlan.where(date: target_dates).index_by(&:date)
    touched_plans = {}

    resolved_changes.each do |date, slot, mode, value, label|
      plan = plans_by_date[date] ||= MealPlan.new(date: date)
      if mode == :exception
        plan.set_slot_exception(slot, kind: value, label: label)
      elsif slot == "lunch"
        plan.lunch_dish_id = value
        plan.lunch_cooked = true
        plan.clear_slot_exception("lunch")
      else
        plan.dinner_dish_id = value
        plan.dinner_cooked = true
        plan.clear_slot_exception("dinner")
      end
      touched_plans[date] = plan
    end

    touched_plans.each_value(&:save!)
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

      dish_hash = {
        "name" => name,
        "categories" => categories,
        "category" => categories.first,
        "ingredients" => ingredients
      }
      raw_id = (dish["id"] || dish[:id]).to_s.strip.presence
      dish_hash["id"] = raw_id if raw_id
      dish_hash
    end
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
        plan.clear_slot_exception("lunch")
        changed = true
      end

      if allow_dinner && dinner_id.present?
        plan.dinner_dish_id = dinner_id
        plan.dinner_cooked = true
        plan.clear_slot_exception("dinner")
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

      existing = Dish.where("LOWER(name) = ?", dish_name.downcase).first
      if existing
        # Catalog immutability (Rule 4): never mutate existing catalog recipes from chat.
        created_map[dish_name.downcase] = existing.id
        created_map[existing.name.downcase] = existing.id
        next
      end

      dish = Dish.new(name: dish_name)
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

  # Checks whether applying the session's proposed dishes, changes, plan, or overrides
  # would schedule or create any dish containing a saved household allergen.
  #
  # @param session [AiChatSession]
  # @param dish_overrides [Hash, ActionController::Parameters, nil]
  # @param plan_overrides [Hash, ActionController::Parameters, nil]
  # @param allow_lunch [Boolean]
  # @param allow_dinner [Boolean]
  # @return [Boolean]
  def session_plan_violates_allergens?(session:, dish_overrides:, plan_overrides:, allow_lunch:, allow_dinner:)
    guard = AllergenGuard.new
    return false unless guard.allergens?

    candidate_dish_ids = Set.new
    candidate_names = Set.new

    included_dishes = extract_dishes_to_persist(session.proposed_dishes, dish_overrides).select { |d| d[:included] }
    included_dishes.each do |d|
      dish_hash = {
        "name" => d[:name].to_s,
        "ingredients" => Array(d[:ingredients]).select { |i| i[:included] }.map { |i| { "name" => i[:name].to_s } }
      }
      return true if guard.violates_new_dish?(dish_hash)

      name = d[:name].to_s.strip.downcase
      candidate_names << name if name.present?
    end

    Array(session.proposed_changes).each do |raw_change|
      next unless raw_change.is_a?(Hash)

      change = raw_change.stringify_keys
      next if change["entry_type"] == "exception" || change["exception_kind"].present?

      if change["dish_id"].present?
        candidate_dish_ids << change["dish_id"].to_i
      elsif change["new_dish_name"].present?
        candidate_names << change["new_dish_name"].to_s.strip.downcase
      end
    end

    if allow_lunch || allow_dinner
      Array(session.proposed_plan).each do |raw_entry|
        next unless raw_entry.is_a?(Hash)

        entry = raw_entry.stringify_keys
        if allow_lunch
          candidate_dish_ids << entry["lunch_dish_id"].to_i if entry["lunch_dish_id"].present?
          candidate_names << entry["lunch_new_dish_name"].to_s.strip.downcase if entry["lunch_new_dish_name"].present?
        end
        if allow_dinner
          candidate_dish_ids << entry["dinner_dish_id"].to_i if entry["dinner_dish_id"].present?
          candidate_names << entry["dinner_new_dish_name"].to_s.strip.downcase if entry["dinner_new_dish_name"].present?
        end
      end

      if plan_overrides.is_a?(Hash) || plan_overrides.respond_to?(:to_unsafe_h)
        raw_overrides = plan_overrides.respond_to?(:to_unsafe_h) ? plan_overrides.to_unsafe_h : plan_overrides.to_h
        raw_overrides.each_value do |day_override|
          next unless day_override.is_a?(Hash)

          str_day = day_override.stringify_keys
          slots = []
          slots << str_day["lunch_dish_id"] if allow_lunch
          slots << str_day["dinner_dish_id"] if allow_dinner
          slots.each do |val|
            str = val.to_s.strip
            next if str.blank?

            if str.start_with?("new:")
              name = str.delete_prefix("new:").strip.downcase
              candidate_names << name if name.present?
            elsif str.to_i.positive?
              candidate_dish_ids << str.to_i
            end
          end
        end
      end
    end

    return true if candidate_names.any? { |name| guard.matching_allergens_for_text(name).any? }

    if candidate_dish_ids.any?
      violating = Dish.includes(dish_ingredients: :ingredient)
                      .where(id: candidate_dish_ids.to_a)
                      .any? { |dish| guard.violates_dish?(dish) }
      return true if violating
    end

    if candidate_names.any?
      violating = Dish.includes(dish_ingredients: :ingredient)
                      .where("LOWER(name) IN (?)", candidate_names.to_a)
                      .any? { |dish| guard.violates_dish?(dish) }
      return true if violating
    end

    false
  end

  # Normalizes a raw supermarket section string to one of Ingredient::SECTIONS.
  #
  # @param raw_section [String, nil]
  # @return [String]
  def normalize_section(raw_section)
    Ingredient.normalize_section(raw_section)
  end
end
