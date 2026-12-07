require "rails_helper"

RSpec.describe WeeklyPlannerJob, type: :job do
  let(:upcoming_week) { PlanningWeek.upcoming }
  let!(:dish) { Dish.create!(name: "Carne mechada", categories: [ "Lunch", "Dinner" ]) }

  before do
    HouseholdSetting.current.update!(auto_plan_enabled: true)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("GEMINI_API_KEY").and_return("test-gemini-key")
  end

  it "skips with 0 LLM calls and records a skipped AgentRun when upcoming week already has meals" do
    MealPlan.create!(date: upcoming_week.start_date, lunch_dish: dish)
    runner = instance_double(Agents::Runner)
    allow(Agents::Runner).to receive(:new).and_return(runner)

    expect(runner).not_to receive(:run!)

    run = nil
    expect {
      run = described_class.perform_now
    }.to change(AgentRun, :count).by(1).and change(MealPlan, :count).by(0)

    expect(run).to be_skipped
    expect(run.skip_reason).to eq("week_already_planned")
    expect(run.total_tokens).to eq(0)
  end

  it "invokes Agents::Runner with trigger: 'scheduled' for PlanningWeek.upcoming when guard passes" do
    runner = instance_double(Agents::Runner)
    allow(Agents::Runner).to receive(:new).and_return(runner)
    expect(runner).to receive(:run!).with(
      target_week: upcoming_week,
      trigger: "scheduled"
    ) do
      AgentRun.create!(
        trigger: "scheduled",
        status: "awaiting_approval",
        target_week_key: upcoming_week.key
      )
    end

    result = nil
    expect {
      result = described_class.perform_now
    }.to change(AgentRun, :count).by(1).and change(MealPlan, :count).by(0)

    expect(result).to be_awaiting_approval
    expect(result.trigger).to eq("scheduled")
    expect(result.target_week_key).to eq(upcoming_week.key)
  end

  it "supports an explicit week_key and force_when_disabled flag for manual Settings triggers" do
    HouseholdSetting.current.update!(auto_plan_enabled: false)
    custom_week = upcoming_week.next
    runner = instance_double(Agents::Runner)
    allow(Agents::Runner).to receive(:new).and_return(runner)
    expect(runner).to receive(:run!).with(
      target_week: custom_week,
      trigger: "scheduled"
    ) do
      AgentRun.create!(
        trigger: "scheduled",
        status: "awaiting_approval",
        target_week_key: custom_week.key
      )
    end

    result = described_class.perform_now(week_key: custom_week.key, force_when_disabled: true)
    expect(result).to be_awaiting_approval
    expect(result.target_week_key).to eq(custom_week.key)
  end
end
