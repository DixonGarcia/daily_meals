require "rails_helper"

RSpec.describe Agents::ScheduledRunGuard do
  let(:upcoming_week) { PlanningWeek.upcoming }
  let!(:dish) { Dish.create!(name: "Pollo guisado", categories: [ "Lunch" ]) }

  before do
    HouseholdSetting.current.update!(auto_plan_enabled: true)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("GEMINI_API_KEY").and_return("test-gemini-key")
  end

  describe "#check" do
    it "allows execution when enabled, API key present, catalog non-empty, and upcoming week is clear" do
      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_allowed
      expect(result).not_to be_blocked
      expect(result.skip_reason).to be_nil
      expect(result.target_week).to eq(upcoming_week)
    end

    it "skips with auto_plan_disabled when household auto_plan_enabled is false" do
      HouseholdSetting.current.update!(auto_plan_enabled: false)

      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_blocked
      expect(result.skip_reason).to eq("auto_plan_disabled")
    end

    it "bypasses auto_plan_disabled when ignore_auto_plan_toggle is true" do
      HouseholdSetting.current.update!(auto_plan_enabled: false)

      result = described_class.new.check(target_week: upcoming_week, ignore_auto_plan_toggle: true)

      expect(result).to be_allowed
    end

    it "skips with missing_api_key when GEMINI_API_KEY is blank" do
      allow(ENV).to receive(:[]).with("GEMINI_API_KEY").and_return("")

      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_blocked
      expect(result.skip_reason).to eq("missing_api_key")
    end

    it "skips with empty_catalog when no dishes exist" do
      Dish.destroy_all

      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_blocked
      expect(result.skip_reason).to eq("empty_catalog")
    end

    it "skips with week_already_planned when upcoming week has at least one assigned meal" do
      MealPlan.create!(date: upcoming_week.start_date, lunch_dish: dish)

      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_blocked
      expect(result.skip_reason).to eq("week_already_planned")
    end

    it "ignores cleared MealPlan rows where both lunch_dish_id and dinner_dish_id are nil" do
      MealPlan.create!(date: upcoming_week.start_date, lunch_dish: nil, dinner_dish: nil)

      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_allowed
    end

    it "skips with existing_draft_or_approved when an awaiting_approval or approved run exists for that week" do
      existing = AgentRun.create!(
        trigger: "scheduled",
        status: "awaiting_approval",
        target_week_key: upcoming_week.key,
        week_start_date: upcoming_week.start_date
      )

      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_blocked
      expect(result.skip_reason).to eq("existing_draft_or_approved")
      expect(result.blocking_run).to eq(existing)
    end

    it "allows execution when only failed, discarded, or skipped runs exist for that week" do
      AgentRun.create!(trigger: "scheduled", status: "failed", target_week_key: upcoming_week.key)
      AgentRun.create!(trigger: "manual", status: "discarded", target_week_key: upcoming_week.key)
      AgentRun.create!(trigger: "scheduled", status: "skipped", skip_reason: "auto_plan_disabled", target_week_key: upcoming_week.key)

      result = described_class.new.check(target_week: upcoming_week)

      expect(result).to be_allowed
    end

    it "skips with already_running when a fresh running run exists for that week" do
      running = AgentRun.create!(
        trigger: "scheduled",
        status: "running",
        target_week_key: upcoming_week.key
      )

      result = described_class.new.check(target_week: upcoming_week, recover_stale: true)

      expect(result).to be_blocked
      expect(result.skip_reason).to eq("already_running")
      expect(result.blocking_run).to eq(running)
    end

    it "recovers stale running runs older than 15 minutes when recover_stale is true" do
      stale = AgentRun.create!(
        trigger: "scheduled",
        status: "running",
        target_week_key: upcoming_week.key,
        created_at: 20.minutes.ago,
        updated_at: 20.minutes.ago
      )

      result = described_class.new.check(target_week: upcoming_week, recover_stale: true)

      expect(result).to be_allowed
      expect(stale.reload.status).to eq("failed")
    end

    it "ignores stale running runs in read-only mode (recover_stale: false) without mutating them" do
      stale = AgentRun.create!(
        trigger: "scheduled",
        status: "running",
        target_week_key: upcoming_week.key,
        created_at: 20.minutes.ago,
        updated_at: 20.minutes.ago
      )

      result = described_class.new.check(target_week: upcoming_week, recover_stale: false)

      expect(result).to be_allowed
      expect(stale.reload.status).to eq("running")
    end
  end

  describe "#record_skip!" do
    it "persists a 0-token skipped AgentRun audit record without touching meal_plans" do
      run = nil
      expect {
        run = described_class.new.record_skip!(
          target_week: upcoming_week,
          skip_reason: "week_already_planned"
        )
      }.to change(AgentRun, :count).by(1).and change(MealPlan, :count).by(0)

      expect(run).to be_skipped
      expect(run.trigger).to eq("scheduled")
      expect(run.skip_reason).to eq("week_already_planned")
      expect(run.total_tokens).to eq(0)
      expect(run.steps_count).to eq(0)
    end
  end
end
