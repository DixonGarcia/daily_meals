module Agents
  # Idempotency and LLM-quota guard for scheduled autonomous weekly planning runs.
  # Evaluates household configuration, credentials, catalog availability, existing meal plans,
  # and active/approved AgentRun records before any LLM token is spent.
  class ScheduledRunGuard
    # Immutable guard evaluation result.
    Result = Struct.new(:allowed, :skip_reason, :target_week, :blocking_run, keyword_init: true) do
      # Returns true when the scheduled run is permitted to execute.
      #
      # @return [Boolean]
      def allowed?
        allowed == true
      end

      # Returns true when the scheduled run should be skipped to protect quota/idempotency.
      #
      # @return [Boolean]
      def blocked?
        !allowed?
      end
    end

    # Evaluates whether an autonomous run for `target_week` should proceed or be skipped.
    # Purely read-only unless `recover_stale: true` is explicitly passed.
    #
    # @param target_week [PlanningWeek] Target ISO week (defaults to PlanningWeek.upcoming).
    # @param recover_stale [Boolean] When true, marks stuck `running` runs older than 15 min as failed first.
    # @param ignore_auto_plan_toggle [Boolean] When true, allows explicit owner-triggered runs even if weekly schedule is paused.
    # @return [Agents::ScheduledRunGuard::Result]
    def check(target_week: PlanningWeek.upcoming, recover_stale: false, ignore_auto_plan_toggle: false)
      AgentRun.recover_stale_running! if recover_stale

      if !ignore_auto_plan_toggle && !HouseholdSetting.current_or_default.auto_plan_enabled?
        return blocked("auto_plan_disabled", target_week)
      end

      if ENV["GEMINI_API_KEY"].blank?
        return blocked("missing_api_key", target_week)
      end

      unless Dish.exists?
        return blocked("empty_catalog", target_week)
      end

      if MealPlan.planned_in_week?(target_week)
        return blocked("week_already_planned", target_week)
      end

      blocking_draft = AgentRun.for_week(target_week.key)
                               .where(status: %w[awaiting_approval approved])
                               .recent
                               .first
      if blocking_draft
        return blocked("existing_draft_or_approved", target_week, blocking_run: blocking_draft)
      end

      running = AgentRun.for_week(target_week.key).active_running.recent.first
      if running
        return blocked("already_running", target_week, blocking_run: running)
      end

      Result.new(allowed: true, skip_reason: nil, target_week: target_week, blocking_run: nil)
    end

    # Persists a 0-token `skipped` AgentRun audit record so the owner can see why a
    # scheduled execution was bypassed without consuming Gemini quota.
    #
    # @param target_week [PlanningWeek] Target ISO week that was evaluated.
    # @param skip_reason [String] One of AgentRun::SKIP_REASONS.
    # @param trigger [String] Origin trigger ("scheduled" or "manual").
    # @return [AgentRun]
    # @raise [ActiveRecord::RecordInvalid] If skip_reason or trigger fails validation.
    def record_skip!(target_week:, skip_reason:, trigger: "scheduled")
      AgentRun.create!(
        trigger: trigger,
        status: "skipped",
        skip_reason: skip_reason,
        target_week_key: target_week.key,
        week_start_date: target_week.start_date,
        provider: "gemini",
        duration_ms: 0,
        input_tokens: 0,
        output_tokens: 0,
        steps_count: 0,
        rationale: I18n.t("agent_runs.skip_reasons.#{skip_reason}", default: skip_reason.humanize)
      )
    end

    private

    # Builds a blocked guard Result.
    #
    # @param reason [String]
    # @param target_week [PlanningWeek]
    # @param blocking_run [AgentRun, nil]
    # @return [Agents::ScheduledRunGuard::Result]
    def blocked(reason, target_week, blocking_run: nil)
      Result.new(
        allowed: false,
        skip_reason: reason,
        target_week: target_week,
        blocking_run: blocking_run
      )
    end
  end
end
