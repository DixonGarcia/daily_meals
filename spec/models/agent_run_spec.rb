require "rails_helper"

RSpec.describe AgentRun, type: :model do
  describe "associations" do
    it "has many agent_steps ordered by step_number with dependent destroy" do
      association = described_class.reflect_on_association(:agent_steps)
      expect(association.macro).to eq(:has_many)
      expect(association.options[:dependent]).to eq(:destroy)
    end
  end

  describe "validations" do
    let(:valid_attributes) do
      {
        trigger: "manual",
        status: "running",
        target_week_key: "2026-W50",
        week_start_date: Date.new(2026, 12, 7),
        provider: "gemini"
      }
    end

    it "is valid with canonical ISO week attributes" do
      expect(described_class.new(valid_attributes)).to be_valid
    end

    it "rejects unknown triggers and statuses" do
      expect(described_class.new(valid_attributes.merge(trigger: "cron"))).not_to be_valid
      expect(described_class.new(valid_attributes.merge(status: "completed"))).not_to be_valid
    end

    it "rejects malformed ISO week keys" do
      run = described_class.new(valid_attributes.merge(target_week_key: "2026-W99"))
      expect(run).not_to be_valid
      expect(run.errors[:target_week_key]).to be_present
    end

    it "derives week_start_date automatically from a valid target_week_key when omitted" do
      run = described_class.new(valid_attributes.except(:week_start_date))
      expect(run).to be_valid
      expect(run.week_start_date).to eq(Date.new(2026, 12, 7))
    end

    it "rejects mismatched week_start_date and overly long goal_prompt" do
      mismatched = described_class.new(valid_attributes.merge(week_start_date: Date.new(2026, 12, 8)))
      expect(mismatched).not_to be_valid
      expect(mismatched.errors[:week_start_date]).to be_present

      too_long = described_class.new(valid_attributes.merge(goal_prompt: "a" * 501))
      expect(too_long).not_to be_valid
      expect(too_long.errors[:goal_prompt]).to be_present
    end
  end

  describe "helpers and scopes" do
    let!(:older_approved) do
      described_class.create!(
        trigger: "manual",
        status: "approved",
        target_week_key: "2026-W49",
        week_start_date: Date.new(2026, 11, 30),
        input_tokens: 400,
        output_tokens: 150
      )
    end

    let!(:pending_run) do
      described_class.create!(
        trigger: "manual",
        status: "awaiting_approval",
        target_week_key: "2026-W50",
        week_start_date: Date.new(2026, 12, 7),
        input_tokens: 1200,
        output_tokens: 350,
        parameters: { "days_scope" => "weekdays" }
      )
    end

    it "returns recent runs newest first and filters awaiting_approval" do
      expect(described_class.recent.first).to eq(pending_run)
      expect(described_class.awaiting_approval).to contain_exactly(pending_run)
    end

    it "exposes positive status predicates, effective_parameters, target_week, and total_tokens" do
      expect(pending_run.awaiting_approval?).to be true
      expect(pending_run.editable?).to be true
      expect(older_approved.approved?).to be true
      expect(older_approved.editable?).to be false

      expect(pending_run.target_week).to eq(PlanningWeek.parse_strict("2026-W50"))
      expect(pending_run.total_tokens).to eq(1550)
      expect(pending_run.effective_parameters).to include(
        "days_scope" => "weekdays",
        "prioritize_pantry" => true,
        "include_lunch" => true,
        "include_dinner" => true
      )
    end

    it "detects self_corrected? when any step has self_correction: true" do
      expect(pending_run.self_corrected?).to be false

      pending_run.agent_steps.create!(
        step_number: 1,
        tool_name: "validate_plan",
        result_summary: "Found repeat dish",
        self_correction: true,
        status: "warning"
      )

      expect(pending_run.reload.self_corrected?).to be true
    end
  end
end
