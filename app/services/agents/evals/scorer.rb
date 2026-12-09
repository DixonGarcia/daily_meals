module Agents
  module Evals
    # Deterministic evaluator scoring an AgentRun against a scenario's expected
    # tool usage, PlanValidator constraints, self-correction behavior, and latency/token budget.
    class Scorer
      # Scores a completed AgentRun for a given scenario and seeded context.
      #
      # @param scenario [Agents::Evals::Scenarios::Scenario]
      # @param agent_run [AgentRun]
      # @param context [Hash] Seeded scenario context passed to scenario.verify_invariants.
      # @return [Hash] Structured score hash for reporting and regression comparison.
      def score(scenario:, agent_run:, context:)
        steps = agent_run.agent_steps.to_a
        called_tools = steps.map(&:tool_name).uniq
        required_tools = Array(scenario.required_tools)

        matched_tools = required_tools.count { |t| called_tools.include?(t) }
        unknown_tool_errors = steps.count { |s| s.status == "error" && !%w[validate_plan save_weekly_draft].include?(s.tool_name) }
        raw_accuracy = required_tools.empty? ? 1.0 : matched_tools.to_f / required_tools.size
        tool_usage_accuracy = [ raw_accuracy - (unknown_tool_errors * 0.25), 0.0 ].max.round(4)

        validator_result = Agents::PlanValidator.new(
          target_week: agent_run.target_week,
          parameters: agent_run.effective_parameters
        ).validate(agent_run.draft_plan)

        invariant_failures = scenario.verify_invariants.call(agent_run, context)
        constraint_passed = agent_run.awaiting_approval? && validator_result[:valid] && invariant_failures.empty?
        constraint_pass_rate = constraint_passed ? 1.0 : 0.0

        self_corrected = agent_run.self_corrected?
        self_correction_ok = !scenario.expect_self_correction || (self_corrected && agent_run.awaiting_approval?)

        within_budget = agent_run.steps_count <= Agents::Runner::MAX_STEPS &&
                        agent_run.total_tokens <= scenario.token_budget &&
                        agent_run.duration_ms.to_i <= scenario.latency_budget_ms

        passed = tool_usage_accuracy == 1.0 &&
                 constraint_pass_rate == 1.0 &&
                 self_correction_ok &&
                 within_budget

        {
          name: scenario.name,
          description: scenario.description,
          status: agent_run.status,
          passed: passed,
          tool_usage_accuracy: tool_usage_accuracy,
          constraint_pass_rate: constraint_pass_rate,
          expect_self_correction: scenario.expect_self_correction,
          self_corrected: self_corrected,
          self_correction_ok: self_correction_ok,
          within_budget: within_budget,
          steps_count: agent_run.steps_count,
          total_tokens: agent_run.total_tokens,
          duration_ms: agent_run.duration_ms.to_i,
          validator_errors: validator_result[:errors],
          invariant_failures: invariant_failures
        }
      end
    end
  end
end
