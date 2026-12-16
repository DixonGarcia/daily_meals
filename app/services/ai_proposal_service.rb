# Manages the lifecycle of a single living AiChatProposal per AiChatSession:
# - Enforces at most one active proposal per session (superseding previous ones on replacement).
# - Supports in-place refinement of slot rows (chg-YYYY-MM-DD-slot) and newly proposed dishes (new_N).
# - Enforces strict catalog recipe immutability (never edits existing catalog Dish/DishIngredient rows).
# - Supports selective slot application while keeping the conversation active, cascading removal
#   of proposed new dishes, and discarding proposals into one-line history entries.
class AiProposalService
  VALID_SLOTS = %w[lunch dinner].freeze
  VALID_ACTIONS = %w[create_new refine_in_place keep_unchanged].freeze

  # Creates, refines in place, or supersedes the session's active AiChatProposal from an assistant turn.
  #
  # @param session [AiChatSession]
  # @param assistant_message [AiChatMessage]
  # @param intent [String]
  # @param proposal_action [String, nil] "create_new", "refine_in_place", "keep_unchanged", or nil.
  # @param proposed_changes [Array<Hash>] Sanitized date-anchored slot changes from the turn.
  # @param new_dishes [Array<Hash>] Sanitized newly proposed dishes from the turn.
  # @param horizon [PlanningHorizon]
  # @return [AiChatProposal, nil] The active proposal (or nil if none exists and turn emitted no proposal).
  def upsert_from_turn!(session:, assistant_message:, intent:, proposal_action:, proposed_changes:, new_dishes:, horizon:)
    action = normalize_action(proposal_action)
    incoming_changes = Array(proposed_changes).select { |c| c.is_a?(Hash) }.map(&:stringify_keys)
    incoming_dishes = filter_out_catalog_dishes(Array(new_dishes))

    ActiveRecord::Base.transaction do
      session.with_lock do
        active = session.ai_chat_proposals.active.first

        if action == "keep_unchanged" || (incoming_changes.empty? && incoming_dishes.empty?)
          return active
        end

        replace_all = (intent == "plan_full_week" || action == "create_new")

        if active && !replace_all
          refine_active_proposal!(
            proposal: active,
            session: session,
            assistant_message: assistant_message,
            incoming_changes: incoming_changes,
            incoming_dishes: incoming_dishes,
            horizon: horizon
          )
        else
          supersede_proposal!(active) if active
          create_active_proposal!(
            session: session,
            assistant_message: assistant_message,
            incoming_changes: incoming_changes,
            incoming_dishes: incoming_dishes
          )
        end
      end
    end
  end

  # Atomically applies ONLY the selected slot changes (and any included newly proposed dishes)
  # from an active AiChatProposal to MealPlan/Dish, marks the proposal as "applied" with a
  # one-line Spanish summary, and keeps the chat session active so the conversation continues.
  #
  # @param proposal [AiChatProposal]
  # @param selected_change_ids [Array<String>, nil] Checked change_ids to apply (nil applies all).
  # @param dish_overrides [Hash, ActionController::Parameters, nil] Optional new dish checkbox/quantity overrides.
  # @return [Hash] Result hash with :applied (Boolean), :applied_count (Integer), :created_dishes_count (Integer), :summary (String, nil).
  def apply!(proposal:, selected_change_ids: nil, dish_overrides: nil)
    session = proposal.ai_chat_session

    ActiveRecord::Base.transaction do
      session.with_lock do
        proposal.reload
        return { applied: false, applied_count: 0, created_dishes_count: 0, summary: nil, reason: :not_active } unless proposal.active?

        all_changes = Array(proposal.proposed_changes).select { |c| c.is_a?(Hash) }.map(&:stringify_keys)
        selected_changes = if selected_change_ids.nil?
                             all_changes.select { |c| c["selected"] != false }
        else
                             allowed = Array(selected_change_ids).map(&:to_s).to_set
                             all_changes.select { |c| allowed.include?(c["change_id"].to_s) }
        end

        dishes_to_create = select_dishes_to_persist(
          proposal.proposed_dishes,
          selected_changes: selected_changes,
          dish_overrides: dish_overrides
        )

        if selected_changes.empty? && dishes_to_create.empty?
          return { applied: false, applied_count: 0, created_dishes_count: 0, summary: nil, reason: :none_selected }
        end

        allergen_violation = detect_allergen_violation(
          selected_changes: selected_changes,
          dishes_to_create: dishes_to_create
        )
        if allergen_violation
          return {
            applied: false,
            applied_count: 0,
            created_dishes_count: 0,
            summary: nil,
            reason: :allergen_violation,
            blocked_dishes: allergen_violation[:blocked_dishes],
            blocked_allergens: allergen_violation[:blocked_allergens]
          }
        end

        created_dishes_by_name, created_count = persist_new_dishes_only!(dishes_to_create)
        applied_changes = apply_selected_changes!(selected_changes, created_dishes_by_name)

        if applied_changes.empty? && created_count.zero?
          return { applied: false, applied_count: 0, created_dishes_count: 0, summary: nil, reason: :none_selected }
        end

        summary = build_applied_summary(applied_changes, created_count: created_count)
        proposal.update!(
          status: "applied",
          applied_at: Time.current,
          applied_summary: summary
        )

        clear_session_staging!(session)

        {
          applied: true,
          applied_count: applied_changes.size,
          created_dishes_count: created_count,
          summary: summary,
          reason: nil
        }
      end
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::InvalidForeignKey => e
    Rails.logger.warn("[AiProposalService#apply!] Failed applying proposal ##{proposal.id}: #{e.class}: #{e.message}")
    { applied: false, applied_count: 0, created_dishes_count: 0, summary: nil, reason: :error }
  end

  # Persists the selected (checked/unchecked) state of a single slot change on an active proposal
  # so unchecked slots survive subsequent turns and reloads.
  #
  # @param proposal [AiChatProposal]
  # @param change_id [String]
  # @param selected [Boolean, String]
  # @return [Hash] Result hash with :found, :reason, :proposal, :selected, :selected_count, :total_count
  def toggle_change!(proposal:, change_id:, selected:)
    session = proposal.ai_chat_session
    target_id = change_id.to_s.strip
    new_selected = ActiveModel::Type::Boolean.new.cast(selected) != false

    ActiveRecord::Base.transaction do
      session.with_lock do
        proposal.reload
        return { found: false, reason: :not_active, proposal: proposal } unless proposal.active?

        changes = Array(proposal.proposed_changes).select { |c| c.is_a?(Hash) }.map(&:stringify_keys)
        matched = changes.find { |c| c["change_id"].to_s == target_id }
        return { found: false, reason: :not_found, proposal: proposal } unless matched

        matched["selected"] = new_selected
        proposal.update!(proposed_changes: changes)
        sync_session_staging!(session, proposal)

        {
          found: true,
          reason: nil,
          proposal: proposal,
          selected: new_selected,
          selected_count: proposal.selected_changes_count,
          total_count: changes.size
        }
      end
    end
  end

  # Removes a newly proposed dish from an active proposal and cascades removal to any slot
  # changes referencing that dish. Discards the proposal if zero changes and zero dishes remain.
  #
  # @param proposal [AiChatProposal]
  # @param dish_id_or_name [String] Stable new_N id or dish name.
  # @return [AiChatProposal]
  def remove_new_dish!(proposal:, dish_id_or_name:)
    session = proposal.ai_chat_session
    target = dish_id_or_name.to_s.strip
    target_down = target.downcase

    ActiveRecord::Base.transaction do
      session.with_lock do
        proposal.reload
        return proposal unless proposal.active?

        existing_dishes = Array(proposal.proposed_dishes).select { |d| d.is_a?(Hash) }.map(&:stringify_keys)
        removed_dish = existing_dishes.find do |d|
          d["id"].to_s == target || d["name"].to_s.strip.downcase == target_down
        end
        return proposal unless removed_dish

        removed_id = removed_dish["id"].to_s
        removed_name_down = removed_dish["name"].to_s.strip.downcase

        remaining_dishes = existing_dishes.reject { |d| d.equal?(removed_dish) }
        remaining_changes = Array(proposal.proposed_changes).select { |c| c.is_a?(Hash) }.map(&:stringify_keys).reject do |change|
          (removed_id.present? && change["new_dish_id"].to_s == removed_id) ||
            (removed_name_down.present? && change["new_dish_name"].to_s.strip.downcase == removed_name_down)
        end

        if remaining_changes.empty? && remaining_dishes.empty?
          proposal.update!(
            status: "discarded",
            discarded_at: Time.current,
            proposed_changes: [],
            proposed_dishes: [],
            applied_summary: I18n.t("ai_chat_sessions.proposals.discarded_summary")
          )
          clear_session_staging!(session)
        else
          proposal.update!(
            proposed_changes: remaining_changes,
            proposed_dishes: remaining_dishes
          )
          sync_session_staging!(session, proposal)
        end

        proposal
      end
    end
  end

  # Discards an active proposal, collapsing it to a one-line history entry and clearing session staging.
  #
  # @param proposal [AiChatProposal]
  # @return [AiChatProposal]
  def discard!(proposal:)
    session = proposal.ai_chat_session

    ActiveRecord::Base.transaction do
      session.with_lock do
        proposal.reload
        return proposal unless proposal.active?

        proposal.update!(
          status: "discarded",
          discarded_at: Time.current,
          applied_summary: I18n.t("ai_chat_sessions.proposals.discarded_summary")
        )
        clear_session_staging!(session)
        proposal
      end
    end
  end

  # Removes any dishes or slot changes matching saved allergens from the session's active proposal.
  # Discards the proposal if zero changes and zero dishes remain.
  #
  # @param session [AiChatSession]
  # @param allergen_guard [AllergenGuard]
  # @return [Integer] Number of removed slot changes and standalone new dishes.
  def purge_allergens_from_active_proposal!(session:, allergen_guard:)
    return 0 unless allergen_guard&.allergens?

    ActiveRecord::Base.transaction do
      session.with_lock do
        proposal = session.ai_chat_proposals.active.first
        return 0 unless proposal

        existing_changes = Array(proposal.proposed_changes).select { |c| c.is_a?(Hash) }.map(&:stringify_keys)
        existing_dishes = Array(proposal.proposed_dishes).select { |d| d.is_a?(Hash) }.map(&:stringify_keys)

        filtered = allergen_guard.filter_proposed_turn(
          proposed_changes: existing_changes,
          new_dishes: existing_dishes
        )

        removed_changes = existing_changes.size - filtered[:proposed_changes].size
        removed_dishes = existing_dishes.size - filtered[:new_dishes].size
        removed_total = removed_changes + removed_dishes
        return 0 if removed_total.zero?

        if filtered[:proposed_changes].empty? && filtered[:new_dishes].empty?
          proposal.update!(
            status: "discarded",
            discarded_at: Time.current,
            proposed_changes: [],
            proposed_dishes: [],
            applied_summary: I18n.t("ai_chat_sessions.proposals.discarded_summary")
          )
          clear_session_staging!(session)
        else
          proposal.update!(
            proposed_changes: filtered[:proposed_changes],
            proposed_dishes: filtered[:new_dishes]
          )
          sync_session_staging!(session, proposal)
        end

        removed_total
      end
    end
  end

  private

  # Checks selected slot changes and new dishes to create against saved household allergies,
  # including existing catalog dishes that would be matched by name during application.
  #
  # @param selected_changes [Array<Hash>]
  # @param dishes_to_create [Array<Hash>]
  # @return [Hash, nil] Hash with :blocked_dishes and :blocked_allergens when violated, nil otherwise.
  def detect_allergen_violation(selected_changes:, dishes_to_create:)
    guard = AllergenGuard.new
    return nil unless guard.allergens?

    normalized_new_dishes = dishes_to_create.map do |d|
      {
        "name" => d[:name].to_s,
        "ingredients" => Array(d[:ingredients]).map { |i| { "name" => i[:name].to_s } }
      }
    end

    filtered = guard.filter_proposed_turn(
      proposed_changes: selected_changes,
      new_dishes: normalized_new_dishes
    )
    blocked_dishes = filtered[:blocked_dishes].dup
    blocked_allergens = filtered[:blocked_allergens].dup

    candidate_names = Set.new
    dishes_to_create.each do |d|
      name = d[:name].to_s.strip.downcase
      candidate_names << name if name.present?
    end
    selected_changes.each do |c|
      next if c["entry_type"] == "exception" || c["exception_kind"].present? || c["dish_id"].present?

      name = c["new_dish_name"].to_s.strip.downcase
      candidate_names << name if name.present?
    end

    if candidate_names.any?
      Dish.includes(dish_ingredients: :ingredient)
          .where("LOWER(name) IN (?)", candidate_names.to_a)
          .each do |existing_dish|
        matched = guard.matching_allergens_for_dish(existing_dish)
        next if matched.empty?

        blocked_dishes << existing_dish.name
        blocked_allergens.concat(matched)
      end
    end

    return nil if blocked_dishes.empty?

    {
      blocked_dishes: blocked_dishes.uniq,
      blocked_allergens: blocked_allergens.uniq
    }
  end

  # Normalizes proposal_action to one of VALID_ACTIONS or nil.
  #
  # @param raw_action [String, nil]
  # @return [String, nil]
  def normalize_action(raw_action)
    val = raw_action.to_s.strip.downcase
    VALID_ACTIONS.include?(val) ? val : nil
  end

  # Defense-in-depth Rule 4: removes any dish matching an existing catalog Dish (case-insensitive)
  # so catalog recipes can never be mutated via chat refinements.
  #
  # @param raw_dishes [Array<Hash>]
  # @return [Array<Hash>]
  def filter_out_catalog_dishes(raw_dishes)
    return [] if raw_dishes.empty?

    existing_names = Dish.pluck(:name).map { |n| n.to_s.strip.downcase }.to_set

    raw_dishes.filter_map do |dish|
      next unless dish.is_a?(Hash)

      d = dish.stringify_keys
      name = d["name"].to_s.strip
      next if name.blank? || existing_names.include?(name.downcase)

      d
    end
  end

  # Marks an existing active proposal as superseded by a newer proposal.
  #
  # @param proposal [AiChatProposal]
  # @return [void]
  def supersede_proposal!(proposal)
    proposal.update!(
      status: "superseded",
      superseded_at: Time.current,
      applied_summary: I18n.t("ai_chat_sessions.proposals.superseded_summary")
    )
  end

  # Creates a brand-new active AiChatProposal with stable new_N dish IDs and linked slot changes.
  #
  # @param session [AiChatSession]
  # @param assistant_message [AiChatMessage]
  # @param incoming_changes [Array<Hash>]
  # @param incoming_dishes [Array<Hash>]
  # @return [AiChatProposal]
  def create_active_proposal!(session:, assistant_message:, incoming_changes:, incoming_dishes:)
    assigned_dishes = assign_new_dish_ids([], incoming_dishes).first
    linked_changes = link_changes_to_new_dishes(incoming_changes, assigned_dishes)

    proposal = session.ai_chat_proposals.create!(
      ai_chat_message: assistant_message,
      status: "active",
      proposed_changes: sort_changes(linked_changes),
      proposed_dishes: assigned_dishes
    )
    sync_session_staging!(session, proposal)
    proposal
  end

  # Updates an existing active AiChatProposal in place: edits/adds new dishes by stable ID or name,
  # propagates any new-dish rename to referencing rows, and upserts slot changes by change_id.
  #
  # @param proposal [AiChatProposal]
  # @param session [AiChatSession]
  # @param assistant_message [AiChatMessage]
  # @param incoming_changes [Array<Hash>]
  # @param incoming_dishes [Array<Hash>]
  # @param horizon [PlanningHorizon]
  # @return [AiChatProposal]
  def refine_active_proposal!(proposal:, session:, assistant_message:, incoming_changes:, incoming_dishes:, horizon:)
    existing_changes = Array(proposal.proposed_changes).select { |c| c.is_a?(Hash) }.map(&:stringify_keys)
    existing_dishes = Array(proposal.proposed_dishes).select { |d| d.is_a?(Hash) }.map(&:stringify_keys)
    previously_referenced_ids = existing_changes.filter_map { |c| c["new_dish_id"].to_s.presence }.to_set
    previously_referenced_names = existing_changes.filter_map { |c| c["new_dish_name"].to_s.strip.downcase.presence }.to_set

    merged_dishes, renamed_by_id, renamed_by_old_name, touched_dish_ids = assign_new_dish_ids(existing_dishes, incoming_dishes)

    merged_changes_map = {}
    existing_changes.each do |change|
      date = PlanningWeek.parse_date(change["date"])
      next unless date && horizon.include?(date)

      # Propagate any in-place rename of a proposed new dish to rows referencing it
      if change["entry_type"] != "exception" && change["dish_id"].blank?
        new_name = renamed_by_id[change["new_dish_id"].to_s] ||
                   renamed_by_old_name[change["new_dish_name"].to_s.strip.downcase]
        if new_name.present?
          change["new_dish_name"] = new_name
          change["dish_name"] = new_name
        end
      end

      key = change_key_for(change)
      if key.present?
        change["change_id"] = key
        merged_changes_map[key] = change
      end
    end

    link_changes_to_new_dishes(incoming_changes, merged_dishes).each do |change|
      key = change_key_for(change)
      if key.present?
        change["change_id"] = key
        merged_changes_map[key] = change
      end
    end

    final_changes = sort_changes(link_changes_to_new_dishes(merged_changes_map.values, merged_dishes))
    final_dishes = prune_orphaned_dishes(
      merged_dishes,
      final_changes: final_changes,
      previously_referenced_ids: previously_referenced_ids,
      previously_referenced_names: previously_referenced_names,
      touched_dish_ids: touched_dish_ids
    )

    proposal.update!(
      ai_chat_message: assistant_message,
      proposed_changes: final_changes,
      proposed_dishes: final_dishes
    )
    sync_session_staging!(session, proposal)
    proposal
  end

  # Merges incoming proposed dishes into existing dishes, preserving stable "new_N" IDs,
  # tracking renames so referencing slot rows update automatically, and recording touched IDs.
  #
  # @param existing_dishes [Array<Hash>]
  # @param incoming_dishes [Array<Hash>]
  # @return [Array(Array<Hash>, Hash<String, String>, Hash<String, String>, Set<String>)]
  def assign_new_dish_ids(existing_dishes, incoming_dishes)
    merged = existing_dishes.map(&:dup)
    by_id = {}
    by_name = {}
    max_num = 0

    merged.each_with_index do |dish, idx|
      id = dish["id"].to_s
      if (match = id.match(/\Anew_(\d+)\z/))
        max_num = [ max_num, match[1].to_i ].max
      else
        max_num += 1
        id = "new_#{max_num}"
        dish["id"] = id
      end
      by_id[id] = idx
      by_name[dish["name"].to_s.strip.downcase] = idx
    end

    renamed_by_id = {}
    renamed_by_old_name = {}
    touched_dish_ids = Set.new

    incoming_dishes.each do |raw|
      dish = raw.stringify_keys
      incoming_id = dish["id"].to_s.strip.presence
      name = dish["name"].to_s.strip
      next if name.blank?

      target_idx = if incoming_id && by_id.key?(incoming_id)
                     by_id[incoming_id]
      elsif by_name.key?(name.downcase)
                     by_name[name.downcase]
      end

      if target_idx
        old_dish = merged[target_idx]
        stable_id = old_dish["id"]
        old_name_down = old_dish["name"].to_s.strip.downcase
        updated = dish.merge("id" => stable_id, "name" => name)
        merged[target_idx] = updated
        touched_dish_ids.add(stable_id)

        if old_name_down != name.downcase
          by_name.delete(old_name_down)
          renamed_by_id[stable_id] = name
          renamed_by_old_name[old_name_down] = name
        end
        by_name[name.downcase] = target_idx
      else
        max_num += 1
        stable_id = "new_#{max_num}"
        created = dish.merge("id" => stable_id, "name" => name)
        by_id[stable_id] = merged.length
        by_name[name.downcase] = merged.length
        touched_dish_ids.add(stable_id)
        merged << created
      end
    end

    [ merged, renamed_by_id, renamed_by_old_name, touched_dish_ids ]
  end

  # Prunes existing proposed dishes that were previously attached to a slot, were replaced by
  # another dish during in-place refinement, and are no longer referenced by any slot.
  # Preserves standalone dishes-only proposals that were never tied to a slot.
  #
  # @param merged_dishes [Array<Hash>]
  # @param final_changes [Array<Hash>]
  # @param previously_referenced_ids [Set<String>]
  # @param previously_referenced_names [Set<String>]
  # @param touched_dish_ids [Set<String>]
  # @return [Array<Hash>]
  def prune_orphaned_dishes(merged_dishes, final_changes:, previously_referenced_ids:, previously_referenced_names:, touched_dish_ids:)
    return merged_dishes if final_changes.empty?

    still_referenced_ids = final_changes.filter_map { |c| c["new_dish_id"].to_s.presence }.to_set
    still_referenced_names = final_changes.filter_map { |c| c["new_dish_name"].to_s.strip.downcase.presence }.to_set

    merged_dishes.select do |dish|
      dish_id = dish["id"].to_s
      dish_name_down = dish["name"].to_s.strip.downcase

      next true if touched_dish_ids.include?(dish_id)
      next true if still_referenced_ids.include?(dish_id) || still_referenced_names.include?(dish_name_down)

      !(previously_referenced_ids.include?(dish_id) || previously_referenced_names.include?(dish_name_down))
    end
  end

  # Returns a deterministic change_id key for a slot change hash.
  #
  # @param change [Hash]
  # @return [String]
  def change_key_for(change)
    explicit = change["change_id"].to_s.strip
    return explicit if explicit.present?

    date = change["date"].to_s.strip
    slot = change["slot"].to_s.strip.downcase
    return "" unless date.present? && VALID_SLOTS.include?(slot)

    "chg-#{date}-#{slot}"
  end

  # Attaches new_dish_id to each change referencing a newly proposed dish.
  #
  # @param changes [Array<Hash>]
  # @param proposed_dishes [Array<Hash>]
  # @return [Array<Hash>]
  def link_changes_to_new_dishes(changes, proposed_dishes)
    by_name = proposed_dishes.each_with_object({}) { |d, map| map[d["name"].to_s.strip.downcase] = d }
    by_id = proposed_dishes.each_with_object({}) { |d, map| map[d["id"].to_s] = d }

    changes.map do |raw|
      change = raw.stringify_keys
      if change["entry_type"] == "exception" || change["exception_kind"].present?
        change["dish_id"] = nil
        change["new_dish_id"] = nil
        change["new_dish_name"] = nil
      elsif change["dish_id"].blank?
        matched = by_id[change["new_dish_id"].to_s] || by_name[change["new_dish_name"].to_s.strip.downcase]
        if matched
          change["new_dish_id"] = matched["id"]
          change["new_dish_name"] = matched["name"]
          change["dish_name"] = matched["name"]
        end
      else
        change["new_dish_id"] = nil
        change["new_dish_name"] = nil
      end
      change
    end
  end

  # Sorts slot changes chronologically by date, then lunch before dinner.
  #
  # @param changes [Array<Hash>]
  # @return [Array<Hash>]
  def sort_changes(changes)
    changes.sort_by { |c| [ c["date"].to_s, c["slot"] == "lunch" ? 0 : 1 ] }
  end

  # Selects which proposed new dishes should be persisted on apply.
  # When dish_overrides are provided, respects user checkboxes/quantities; otherwise persists
  # proposed new dishes referenced by checked slots (or all when proposal has dishes-only).
  #
  # @param proposed_dishes [Array<Hash>]
  # @param selected_changes [Array<Hash>]
  # @param dish_overrides [Hash, ActionController::Parameters, nil]
  # @return [Array<Hash>]
  def select_dishes_to_persist(proposed_dishes, selected_changes:, dish_overrides:)
    raw_dishes = Array(proposed_dishes).select { |d| d.is_a?(Hash) }.map(&:stringify_keys)
    return [] if raw_dishes.empty?

    if dish_overrides.present? && (dish_overrides.is_a?(Hash) || dish_overrides.respond_to?(:to_unsafe_h))
      raw_hash = dish_overrides.respond_to?(:to_unsafe_h) ? dish_overrides.to_unsafe_h : dish_overrides.to_h
      bool = ActiveModel::Type::Boolean.new
      return raw_hash.values.filter_map do |d_val|
        next unless d_val.is_a?(Hash)

        d = d_val.with_indifferent_access
        next unless bool.cast(d.fetch(:included, "1"))

        raw_ings = d[:ingredients].is_a?(Hash) ? d[:ingredients].values : []
        {
          name: d[:name].to_s.strip,
          categories: d[:categories],
          category: d[:category],
          ingredients: raw_ings.filter_map do |i_val|
            next unless i_val.is_a?(Hash)

            i = i_val.with_indifferent_access
            next unless bool.cast(i.fetch(:included, "1"))

            {
              name: i[:name].to_s.strip,
              supermarket_section: i[:supermarket_section],
              suggested_quantity: i[:suggested_quantity]
            }
          end
        }
      end
    end

    referenced_ids = selected_changes.filter_map { |c| c["new_dish_id"].presence }.to_set
    referenced_names = selected_changes.filter_map { |c| c["new_dish_name"].to_s.strip.downcase.presence }.to_set

    filtered = if selected_changes.any?
                 raw_dishes.select do |d|
                   referenced_ids.include?(d["id"].to_s) || referenced_names.include?(d["name"].to_s.strip.downcase)
                 end
    else
                 raw_dishes
    end

    filtered.map do |d|
      {
        name: d["name"].to_s.strip,
        categories: d["categories"],
        category: d["category"],
        ingredients: Array(d["ingredients"]).filter_map do |i|
          next unless i.is_a?(Hash)

          {
            name: (i["name"] || i[:name]).to_s.strip,
            supermarket_section: i["supermarket_section"] || i[:supermarket_section],
            suggested_quantity: i["suggested_quantity"] || i[:suggested_quantity]
          }
        end
      }
    end
  end

  # Creates ONLY truly new Dish records (never mutates existing catalog dishes or their recipes).
  #
  # @param dishes_source [Array<Hash>]
  # @return [Array(Hash<String, Integer>, Integer)] Map of downcased name => dish.id and count of newly created dishes.
  def persist_new_dishes_only!(dishes_source)
    return [ {}, 0 ] if dishes_source.empty?

    existing_by_downcase = Dish.pluck(:id, :name).each_with_object({}) do |(id, name), map|
      map[name.to_s.strip.downcase] = id
    end
    created_map = {}
    created_count = 0

    dishes_source.each do |dish_data|
      dish_name = dish_data[:name].to_s.strip
      next if dish_name.blank?

      if (existing_id = existing_by_downcase[dish_name.downcase])
        # Catalog immutability: reuse existing Dish ID without editing its categories or ingredients.
        created_map[dish_name.downcase] = existing_id
        next
      end

      categories = Array(dish_data[:categories] || dish_data[:category]).filter_map do |c|
        str = c.to_s.strip
        Dish::CATEGORIES.include?(str) ? str : nil
      end.uniq.presence || [ "Lunch" ]

      dish = Dish.new(name: dish_name)
      dish.categories = categories
      dish.save!
      created_count += 1

      Array(dish_data[:ingredients]).each do |ing_data|
        ing_name = ing_data[:name].to_s.strip
        next if ing_name.blank?

        ingredient = Ingredient.find_or_create_normalized!(
          name: ing_name,
          supermarket_section: Ingredient.normalize_section(ing_data[:supermarket_section])
        )
        di = DishIngredient.find_or_initialize_by(dish: dish, ingredient: ingredient)
        di.suggested_quantity = ing_data[:suggested_quantity].to_s.strip.presence || "1 unidad"
        di.save!
      end

      created_map[dish_name.downcase] = dish.id
      created_map[dish.name.downcase] = dish.id
      existing_by_downcase[dish.name.downcase] = dish.id
    end

    [ created_map, created_count ]
  end

  # Applies selected date-anchored changes directly to MealPlan, touching ONLY checked slots.
  #
  # @param selected_changes [Array<Hash>]
  # @param created_dishes_by_name [Hash<String, Integer>]
  # @return [Array<Hash>] The changes that were actually applied.
  def apply_selected_changes!(selected_changes, created_dishes_by_name)
    dish_rows = Dish.pluck(:id, :name)
    valid_dish_ids = dish_rows.map(&:first).to_set
    valid_dish_ids.merge(created_dishes_by_name.values)
    by_name = dish_rows.each_with_object({}) { |(id, name), h| h[name.downcase] = id }

    resolved = selected_changes.filter_map do |change|
      date = PlanningWeek.parse_date(change["date"])
      slot = change["slot"].to_s.strip.downcase
      next unless date && VALID_SLOTS.include?(slot)

      if change["entry_type"] == "exception" || change["exception_kind"].present?
        exc_kind = change["exception_kind"].to_s.strip.downcase
        exc_label = change["exception_label"].to_s.strip.presence
        next [ date, slot, :exception, exc_kind, exc_label, change ]
      end

      raw_dish_id = change["dish_id"]
      dish_id = raw_dish_id.present? && valid_dish_ids.include?(raw_dish_id.to_i) ? raw_dish_id.to_i : nil
      new_name = change["new_dish_name"].to_s.strip
      if dish_id.nil? && new_name.present?
        dish_id = created_dishes_by_name[new_name.downcase] || by_name[new_name.downcase]
      end
      next if dish_id.blank?

      [ date, slot, :dish, dish_id, nil, change ]
    end
    return [] if resolved.empty?

    target_dates = resolved.map(&:first).uniq
    plans_by_date = MealPlan.where(date: target_dates).index_by(&:date)
    touched_plans = {}

    resolved.each do |date, slot, mode, value, label, _change|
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
    resolved.map(&:last)
  end

  # Builds a concise one-line Spanish summary for applied proposals.
  #
  # @param applied_changes [Array<Hash>]
  # @param created_count [Integer]
  # @return [String]
  def build_applied_summary(applied_changes, created_count:)
    if applied_changes.any?
      labels = applied_changes.first(3).map do |c|
        slot_label = c["slot"] == "lunch" ? I18n.t("meal_plans.index.lunch") : I18n.t("meal_plans.index.dinner")
        "#{c['date_label'].presence || c['date']} · #{slot_label}"
      end
      detail = labels.join(", ")
      detail += ", …" if applied_changes.size > 3

      I18n.t("ai_chat_sessions.proposals.applied_changes_summary", count: applied_changes.size, detail: detail)
    else
      I18n.t("ai_chat_sessions.proposals.applied_dishes_summary", count: created_count)
    end
  end

  # Synchronizes transitional session staging fields with the active proposal.
  #
  # @param session [AiChatSession]
  # @param proposal [AiChatProposal]
  # @return [void]
  def sync_session_staging!(session, proposal)
    changes = Array(proposal.proposed_changes)
    primary_week = if changes.any? && (first_date = PlanningWeek.parse_date(changes.first["date"]))
                     PlanningWeek.new(first_date)
    else
                     session.target_week
    end

    session.update!(
      status: "active",
      phase: changes.any? ? "proposed" : "discussing",
      proposed_changes: changes,
      proposed_plan: build_transitional_proposed_plan(changes, week: primary_week),
      proposed_dishes: Array(proposal.proposed_dishes),
      week_start_date: primary_week.start_date
    )
  end

  # Builds a transitional weekday-keyed proposed_plan array for a given week from date-anchored changes.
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

  # Clears transitional session staging fields while keeping the conversation active.
  #
  # @param session [AiChatSession]
  # @return [void]
  def clear_session_staging!(session)
    session.update!(
      status: "active",
      phase: "discussing",
      proposed_changes: [],
      proposed_plan: [],
      proposed_dishes: [],
      ready_to_generate: false
    )
  end
end
