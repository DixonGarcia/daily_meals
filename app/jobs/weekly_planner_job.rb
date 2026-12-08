require "zlib"

# Recurring background job (Solid Queue) that autonomously prepares a weekly meal plan
# draft for the upcoming week (`PlanningWeek.upcoming`) every Friday afternoon in Caracas time.
# Protects Gemini quota via Agents::ScheduledRunGuard, recovers stale runs, serializes
# concurrency per week, and never writes silently to `meal_plans`.
class WeeklyPlannerJob < ApplicationJob
  queue_as :default

  # Serialize concurrent executions targeting the same ISO week when Solid Queue is active.
  limits_concurrency to: 1,
                     key: lambda { |*args, **kwargs|
                       opts = args.first.is_a?(Hash) ? args.first : {}
                       raw_week_key = kwargs[:week_key] || opts[:week_key] || opts["week_key"]
                       normalized_key = PlanningWeek.parse_strict(raw_week_key)&.key || PlanningWeek.upcoming.key
                       "weekly_planner:#{normalized_key}"
                     },
                     duration: 10.minutes

  # Executes the guarded autonomous weekly planning workflow for the target ISO week.
  #
  # @param week_key [String, nil] Optional canonical ISO week key (defaults to PlanningWeek.upcoming).
  # @param force_when_disabled [Boolean] Bypass auto_plan_enabled toggle for explicit owner manual enqueue.
  # @return [AgentRun] The resulting awaiting_approval, failed, or skipped AgentRun record.
  def perform(week_key: nil, force_when_disabled: false)
    target_week = PlanningWeek.parse_strict(week_key) || PlanningWeek.upcoming
    guard = Agents::ScheduledRunGuard.new

    with_week_advisory_lock(target_week.key) do |acquired|
      unless acquired
        return guard.record_skip!(target_week: target_week, skip_reason: "already_running", trigger: "scheduled")
      end

      check_result = guard.check(
        target_week: target_week,
        recover_stale: true,
        ignore_auto_plan_toggle: force_when_disabled
      )

      if check_result.blocked?
        return guard.record_skip!(
          target_week: target_week,
          skip_reason: check_result.skip_reason,
          trigger: "scheduled"
        )
      end

      Agents::Runner.new.run!(
        target_week: target_week,
        trigger: "scheduled"
      )
    rescue ActiveRecord::RecordNotUnique
      guard.record_skip!(target_week: target_week, skip_reason: "already_running", trigger: "scheduled")
    end
  end

  private

  # Acquires a non-blocking PostgreSQL session advisory lock keyed by ISO week
  # to prevent duplicate parallel LLM invocations even outside Solid Queue.
  #
  # @param week_key [String]
  # @yieldparam acquired [Boolean]
  # @return [Object]
  def with_week_advisory_lock(week_key)
    lock_id = Zlib.crc32("daily_meals:weekly_planner:#{week_key}") & 0x7fffffff
    ActiveRecord::Base.with_connection do |conn|
      lock_sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?)", lock_id ])
      acquired = ActiveModel::Type::Boolean.new.cast(conn.select_value(lock_sql)) == true
      begin
        yield acquired
      ensure
        if acquired
          begin
            unlock_sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_unlock(?)", lock_id ])
            conn.select_value(unlock_sql)
          rescue ActiveRecord::ActiveRecordError => e
            Rails.logger.warn("[WeeklyPlannerJob] Failed to release advisory lock #{lock_id}: #{e.message}")
          end
        end
      end
    end
  end
end
