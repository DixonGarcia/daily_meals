require "rails_helper"

RSpec.describe "Agent Eval Harness", :eval do
  describe Agents::Evals::SuiteRunner do
    it "passes all 5 deterministic Venezuelan scenarios with 100% tool accuracy, constraints, and self-correction" do
      report = described_class.new(live: false, persist_report: false).run

      expect(report[:mode]).to eq("offline")
      expect(report[:total_scenarios]).to eq(5)
      expect(report[:passed_scenarios]).to eq(5)
      expect(report[:pass_rate]).to eq(1.0)
      expect(report[:avg_tool_usage_accuracy]).to eq(1.0)
      expect(report[:avg_constraint_pass_rate]).to eq(1.0)
      expect(report[:self_correction_rate]).to eq(1.0)

      by_name = report[:scenarios].index_by { |s| s[:name] }
      expect(by_name.keys).to match_array(%w[
        aging_proteins_priority
        dietary_self_correction
        recent_history_skipped
        shopping_optimization
        small_catalog_resilience
      ])

      expect(by_name["dietary_self_correction"][:self_corrected]).to be true
      expect(by_name["aging_proteins_priority"][:passed]).to be true
      expect(by_name["recent_history_skipped"][:passed]).to be true
      expect(by_name["shopping_optimization"][:passed]).to be true
      expect(by_name["small_catalog_resilience"][:passed]).to be true
    end

    it "leaves the database completely clean after running scenarios (transactional isolation)" do
      expect {
        described_class.new(live: false, persist_report: false).run(scenario_name: "aging_proteins_priority")
      }.to change(Dish, :count).by(0)
        .and change(Ingredient, :count).by(0)
        .and change(MealPlan, :count).by(0)
        .and change(AgentRun, :count).by(0)
    end

    it "compares two eval reports and detects metric regressions" do
      baseline = {
        "pass_rate" => 1.0,
        "avg_tool_usage_accuracy" => 1.0,
        "avg_constraint_pass_rate" => 1.0,
        "self_correction_rate" => 1.0,
        "total_tokens" => 5000
      }
      regressed = {
        "pass_rate" => 0.8,
        "avg_tool_usage_accuracy" => 0.9,
        "avg_constraint_pass_rate" => 0.8,
        "self_correction_rate" => 0.5,
        "total_tokens" => 6500
      }

      diff = described_class.compare(current: regressed, baseline: baseline)

      expect(diff[:regressed]).to be true
      expect(diff[:pass_rate_delta]).to be_within(0.001).of(-0.2)
      expect(diff[:self_correction_delta]).to be_within(0.001).of(-0.5)
      expect(diff[:token_delta]).to eq(1500)
    end

    it "detects self_correction_rate regression even when other metrics remain unchanged" do
      baseline = {
        "pass_rate" => 1.0,
        "avg_tool_usage_accuracy" => 1.0,
        "avg_constraint_pass_rate" => 1.0,
        "self_correction_rate" => 1.0,
        "total_tokens" => 5000
      }
      current = baseline.merge("self_correction_rate" => 0.0)

      diff = described_class.compare(current: current, baseline: baseline)

      expect(diff[:regressed]).to be true
      expect(diff[:self_correction_delta]).to eq(-1.0)
    end

    it "returns nil from load_latest_report when JSON is malformed or not a Hash" do
      Tempfile.create([ "agent_eval", ".json" ]) do |file|
        file.write("[1, 2, 3]")
        file.flush
        expect(described_class.load_latest_report(path: file.path)).to be_nil

        file.rewind
        file.truncate(0)
        file.write("{invalid")
        file.flush
        expect(described_class.load_latest_report(path: file.path)).to be_nil
      end
    end

    it "refuses to run destructive scenario seeding in production" do
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("production"))

      expect {
        Agents::Evals::Scenarios.seed_clean_catalog!
      }.to raise_error(RuntimeError, /production/)
    end
  end

  describe "live Gemini evaluation", :live_eval do
    it "runs the aging_proteins_priority scenario against live Gemini when LIVE_EVAL=1" do
      report = Agents::Evals::SuiteRunner.new(live: true, persist_report: false).run(scenario_name: "aging_proteins_priority")
      expect(report[:total_scenarios]).to eq(1)
      expect(report[:scenarios].first[:constraint_pass_rate]).to eq(1.0)
    end
  end
end
