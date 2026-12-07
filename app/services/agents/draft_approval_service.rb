module Agents
  # Handles Human-in-the-Loop (HITL) approval and dismissal of autonomous weekly planner drafts.
  # Guarantees atomic writes to `meal_plans` only when the owner explicitly approves a draft
  # in `awaiting_approval` status, with optional pre-apply edits per weekday.
  class DraftApprovalService
    # Applies an awaiting_approval draft (merged with optional owner edits) to `meal_plans`
    # inside a single database transaction and marks the AgentRun as `approved`.
    #
    # @param agent_run [AgentRun]
    # @param plan_overrides [Hash, nil] Optional map of weekday name => `{ lunch_dish_id:, dinner_dish_id: }`.
    # @return [Boolean] true if applied and marked approved; false otherwise.
    def approve!(agent_run:, plan_overrides: nil)
      return false unless agent_run

      success = false
      agent_run.with_lock do
        return false unless agent_run.awaiting_approval?

        merged_entries = merge_overrides(agent_run, plan_overrides)
        return false if merged_entries.empty?

        unless MealPlan.save_week!(agent_run.target_week, merged_entries)
          raise ActiveRecord::Rollback
        end

        agent_run.update!(
          status: "approved",
          draft_plan: merged_entries,
          approved_at: Time.current
        )
        success = true
      end

      success
    rescue ActiveRecord::RecordInvalid, ActiveRecord::InvalidForeignKey
      false
    end

    # Discards an awaiting_approval draft without modifying `meal_plans`.
    #
    # @param agent_run [AgentRun]
    # @return [Boolean]
    def discard!(agent_run:)
      return false unless agent_run

      agent_run.with_lock do
        return false unless agent_run.awaiting_approval?

        agent_run.update!(
          status: "discarded",
          discarded_at: Time.current
        )
      end
      true
    end

    private

    # Merges optional owner weekday overrides onto the persisted draft_plan entries.
    #
    # @param agent_run [AgentRun]
    # @param plan_overrides [Hash, nil]
    # @return [Array<Hash>]
    def merge_overrides(agent_run, plan_overrides)
      week = agent_run.target_week
      scoped_days = agent_run.effective_parameters["days_scope"] == "weekdays" ? MealPlan::DAYS_OF_WEEK.first(5) : MealPlan::DAYS_OF_WEEK

      base_by_day = Array(agent_run.draft_plan).each_with_object({}) do |item, hash|
        next unless item.is_a?(Hash)

        day = (item["day"] || item[:day]).to_s.strip
        next unless MealPlan::DAYS_OF_WEEK.include?(day)

        hash[day] = {
          "day" => day,
          "date" => week.date_for_weekday(day).iso8601,
          "lunch_dish_id" => parse_dish_id(item["lunch_dish_id"] || item[:lunch_dish_id]),
          "dinner_dish_id" => parse_dish_id(item["dinner_dish_id"] || item[:dinner_dish_id])
        }
      end

      if plan_overrides.is_a?(Hash)
        plan_overrides.each do |raw_day, attrs|
          day = raw_day.to_s.strip
          next unless MealPlan::DAYS_OF_WEEK.include?(day)
          next unless attrs.is_a?(Hash)

          str_attrs = attrs.stringify_keys
          lunch_id = str_attrs.key?("lunch_dish_id") ? parse_dish_id(str_attrs["lunch_dish_id"]) : nil
          dinner_id = str_attrs.key?("dinner_dish_id") ? parse_dish_id(str_attrs["dinner_dish_id"]) : nil

          # Never overwrite out-of-scope days (e.g. Saturday/Sunday in weekdays mode) with empty slots
          if !scoped_days.include?(day) && !base_by_day.key?(day) && lunch_id.nil? && dinner_id.nil?
            next
          end

          existing = base_by_day[day] || {
            "day" => day,
            "date" => week.date_for_weekday(day).iso8601,
            "lunch_dish_id" => nil,
            "dinner_dish_id" => nil
          }

          existing["lunch_dish_id"] = lunch_id if str_attrs.key?("lunch_dish_id")
          existing["dinner_dish_id"] = dinner_id if str_attrs.key?("dinner_dish_id")
          base_by_day[day] = existing
        end
      end

      MealPlan::DAYS_OF_WEEK.filter_map { |day| base_by_day[day] }
    end

    # Parses an optional integer dish ID, returning nil for blank values.
    #
    # @param value [Object]
    # @return [Integer, nil]
    def parse_dish_id(value)
      return nil if value.blank?

      parsed = value.to_i
      parsed.positive? ? parsed : nil
    end
  end
end
