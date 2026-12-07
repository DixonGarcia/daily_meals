require "json"
require "fileutils"

module Agents
  module Evals
    # Executes the deterministic (or opt-in live Gemini) Weekly Planner Agent evaluation suite
    # inside rolled-back PostgreSQL transactions so dev/test data is never polluted.
    class SuiteRunner
      # Default path where the latest JSON eval summary is stored for Settings UI and diffing.
      REPORT_PATH = Rails.root.join("tmp", "agent_eval_latest.json")

      # Initializes the suite runner.
      #
      # @param live [Boolean] When true, uses real Agents::GeminiAdapter instead of offline ScriptedAdapter.
      # @param persist_report [Boolean] When true, writes the JSON report to REPORT_PATH.
      def initialize(live: false, persist_report: true)
        @live = live
        @persist_report = persist_report
        @scorer = Scorer.new
      end

      # Runs all evaluation scenarios (or a single named scenario) and returns an aggregated report.
      #
      # @param scenario_name [String, nil] Optional scenario name filter.
      # @return [Hash]
      # @raise [ArgumentError] If scenario_name does not match a known scenario.
      def run(scenario_name: nil)
        selected = if scenario_name.present?
                     found = Scenarios.find(scenario_name)
                     raise ArgumentError, "Unknown eval scenario: #{scenario_name}" unless found

                     [ found ]
        else
                     Scenarios.all
        end

        results = selected.map { |scenario| run_isolated_scenario(scenario) }
        report = aggregate(results)
        write_report(report) if @persist_report
        report
      end

      # Loads the latest persisted eval report from disk if present and valid JSON object.
      #
      # @param path [Pathname, String]
      # @return [Hash, nil]
      def self.load_latest_report(path: REPORT_PATH)
        return nil unless File.exist?(path)

        parsed = JSON.parse(File.read(path))
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError, SystemCallError
        nil
      end

      # Compares a current eval report against a baseline report to detect metric regressions.
      #
      # @param current [Hash]
      # @param baseline [Hash]
      # @return [Hash]
      def self.compare(current:, baseline:)
        curr = current.stringify_keys
        base = baseline.stringify_keys

        pass_delta = (curr["pass_rate"].to_f - base["pass_rate"].to_f).round(4)
        tool_delta = (curr["avg_tool_usage_accuracy"].to_f - base["avg_tool_usage_accuracy"].to_f).round(4)
        constraint_delta = (curr["avg_constraint_pass_rate"].to_f - base["avg_constraint_pass_rate"].to_f).round(4)
        self_correction_delta = (curr["self_correction_rate"].to_f - base["self_correction_rate"].to_f).round(4)
        token_delta = curr["total_tokens"].to_i - base["total_tokens"].to_i

        regressed = pass_delta.negative? ||
                    tool_delta.negative? ||
                    constraint_delta.negative? ||
                    self_correction_delta.negative?

        {
          regressed: regressed,
          pass_rate_delta: pass_delta,
          tool_usage_delta: tool_delta,
          constraint_pass_delta: constraint_delta,
          self_correction_delta: self_correction_delta,
          token_delta: token_delta
        }
      end

      private

      # Executes a single scenario inside a rolled-back DB transaction so no fixture data persists.
      #
      # @param scenario [Agents::Evals::Scenarios::Scenario]
      # @return [Hash]
      def run_isolated_scenario(scenario)
        scored = nil

        ActiveRecord::Base.transaction(requires_new: true) do
          context = scenario.setup.call
          adapter = @live ? Agents::GeminiAdapter.new : ScriptedAdapter.new(scenario: scenario)
          target_week = PlanningWeek.parse_strict(scenario.target_week_key)

          agent_run = Agents::Runner.new(adapter: adapter).run!(
            target_week: target_week,
            goal_prompt: scenario.goal_prompt,
            trigger: "manual"
          )

          scored = @scorer.score(scenario: scenario, agent_run: agent_run, context: context)
          raise ActiveRecord::Rollback
        end

        scored
      end

      # Aggregates per-scenario scores into a suite summary hash.
      #
      # @param results [Array<Hash>]
      # @return [Hash]
      def aggregate(results)
        total = results.size
        passed = results.count { |r| r[:passed] }
        self_correction_cases = results.select { |r| r[:expect_self_correction] }
        self_correction_rate = if self_correction_cases.empty?
                                 1.0
        else
                                 (self_correction_cases.count { |r| r[:self_correction_ok] }.to_f / self_correction_cases.size).round(4)
        end

        {
          mode: @live ? "live" : "offline",
          ran_at: Time.current.iso8601,
          total_scenarios: total,
          passed_scenarios: passed,
          pass_rate: total.zero? ? 0.0 : (passed.to_f / total).round(4),
          avg_tool_usage_accuracy: average(results.map { |r| r[:tool_usage_accuracy] }),
          avg_constraint_pass_rate: average(results.map { |r| r[:constraint_pass_rate] }),
          self_correction_rate: self_correction_rate,
          avg_duration_ms: average(results.map { |r| r[:duration_ms].to_f }).round,
          total_tokens: results.sum { |r| r[:total_tokens].to_i },
          scenarios: results
        }
      end

      # Computes rounded arithmetic mean for a non-empty numeric array.
      #
      # @param values [Array<Numeric>]
      # @return [Float]
      def average(values)
        return 0.0 if values.empty?

        (values.sum.to_f / values.size).round(4)
      end

      # Atomically writes the aggregated report as formatted JSON to REPORT_PATH.
      #
      # @param report [Hash]
      # @return [void]
      def write_report(report)
        FileUtils.mkdir_p(REPORT_PATH.dirname)
        tmp_path = REPORT_PATH.dirname.join("#{REPORT_PATH.basename}.tmp.#{Process.pid}.#{Thread.current.object_id}")
        File.write(tmp_path, JSON.pretty_generate(report))
        File.rename(tmp_path, REPORT_PATH)
      end
    end
  end
end
