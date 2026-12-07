require "rails_helper"

RSpec.describe AgentStep, type: :model do
  describe "associations" do
    it "belongs to agent_run" do
      association = described_class.reflect_on_association(:agent_run)
      expect(association.macro).to eq(:belongs_to)
    end
  end

  describe "validations" do
    let!(:run) do
      AgentRun.create!(
        trigger: "manual",
        status: "running",
        target_week_key: "2026-W50",
        week_start_date: Date.new(2026, 12, 7)
      )
    end

    it "is valid with positive step_number, tool_name, and valid status" do
      step = described_class.new(
        agent_run: run,
        step_number: 1,
        tool_name: "get_pantry_inventory",
        arguments_json: {},
        result_summary: "Found 5 ingredients in stock",
        duration_ms: 12,
        status: "ok"
      )
      expect(step).to be_valid
      expect(step.ok?).to be true
    end

    it "enforces uniqueness of step_number scoped to agent_run_id" do
      described_class.create!(
        agent_run: run,
        step_number: 1,
        tool_name: "get_pantry_inventory",
        status: "ok"
      )
      duplicate = described_class.new(
        agent_run: run,
        step_number: 1,
        tool_name: "get_diet_guidelines",
        status: "ok"
      )
      expect(duplicate).not_to be_valid
    end

    it "rejects non-positive step_number, negative duration_ms, or invalid status" do
      expect(described_class.new(agent_run: run, step_number: 0, tool_name: "x", status: "ok")).not_to be_valid
      expect(described_class.new(agent_run: run, step_number: 1, tool_name: "x", duration_ms: -5, status: "ok")).not_to be_valid
      expect(described_class.new(agent_run: run, step_number: 1, tool_name: "x", status: "unknown")).not_to be_valid
    end
  end
end
