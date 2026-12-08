namespace :agent do
  desc "Run the Weekly Planner Agent Eval Harness (SCENARIO=name optional, LIVE=1 for real Gemini)"
  task eval: :environment do
    abort("Refusing to run Agent Eval Harness in production environment.") if Rails.env.production?

    live = ENV["LIVE"] == "1"
    scenario_name = ENV["SCENARIO"].presence

    report = Agents::Evals::SuiteRunner.new(live: live, persist_report: scenario_name.nil?).run(scenario_name: scenario_name)

    puts "=== DailyMeals Agent Eval Harness (#{report[:mode]}) ==="
    puts "Pass rate: #{(report[:pass_rate] * 100).round(1)}% (#{report[:passed_scenarios]}/#{report[:total_scenarios]})"
    puts "Tool accuracy: #{(report[:avg_tool_usage_accuracy] * 100).round(1)}% | Constraints: #{(report[:avg_constraint_pass_rate] * 100).round(1)}% | Self-correction: #{(report[:self_correction_rate] * 100).round(1)}%"
    puts "Total tokens: #{report[:total_tokens]} | Avg duration: #{report[:avg_duration_ms]}ms"
    puts ""

    report[:scenarios].each do |sc|
      badge = sc[:passed] ? "PASS" : "FAIL"
      puts format("  [%s] %-26s tools=%.0f%% constraints=%.0f%% steps=%d tokens=%d (%dms)",
                  badge,
                  sc[:name],
                  sc[:tool_usage_accuracy] * 100,
                  sc[:constraint_pass_rate] * 100,
                  sc[:steps_count],
                  sc[:total_tokens],
                  sc[:duration_ms])
      sc[:invariant_failures].each { |msg| puts "         -> #{msg}" }
      sc[:validator_errors].each { |msg| puts "         -> validator: #{msg}" }
    end

    abort("Agent Eval Harness failed!") if report[:passed_scenarios] < report[:total_scenarios]
  end

  namespace :eval do
    desc "Compare a fresh Agent Eval run against a saved baseline JSON report (BASELINE=path optional)"
    task compare: :environment do
      abort("Refusing to run Agent Eval Harness in production environment.") if Rails.env.production?

      baseline_path = ENV["BASELINE"].presence || Agents::Evals::SuiteRunner::REPORT_PATH
      baseline = Agents::Evals::SuiteRunner.load_latest_report(path: baseline_path)
      abort("No baseline report found at #{baseline_path}. Run `bin/rails agent:eval` first.") unless baseline

      current = Agents::Evals::SuiteRunner.new(live: ENV["LIVE"] == "1", persist_report: false).run
      diff = Agents::Evals::SuiteRunner.compare(current: current, baseline: baseline)

      puts "=== Agent Eval Comparison vs #{baseline_path} ==="
      puts "Pass rate delta:       #{format('%+.1f%%', diff[:pass_rate_delta] * 100)}"
      puts "Tool accuracy delta:   #{format('%+.1f%%', diff[:tool_usage_delta] * 100)}"
      puts "Constraint pass delta: #{format('%+.1f%%', diff[:constraint_pass_delta] * 100)}"
      puts "Self-correction delta: #{format('%+.1f%%', diff[:self_correction_delta] * 100)}"
      puts "Token delta:           #{format('%+d', diff[:token_delta])}"

      abort("Eval regression detected!") if diff[:regressed]
      puts "No regressions detected."
    end
  end
end
