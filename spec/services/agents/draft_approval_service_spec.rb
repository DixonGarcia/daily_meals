require "rails_helper"

RSpec.describe Agents::DraftApprovalService do
  let(:target_week) { PlanningWeek.parse_strict("2026-W50") }
  let!(:dish_a) { Dish.create!(name: "Pollo guisado", categories: [ "Lunch", "Dinner" ]) }
  let!(:dish_b) { Dish.create!(name: "Pasta boloñesa", categories: [ "Lunch", "Dinner" ]) }
  let!(:dish_c) { Dish.create!(name: "Arepa con queso", categories: [ "Dinner" ]) }

  let!(:agent_run) do
    AgentRun.create!(
      trigger: "manual",
      status: "awaiting_approval",
      target_week_key: target_week.key,
      week_start_date: target_week.start_date,
      draft_plan: [
        { "day" => "Monday", "date" => target_week.date_for_weekday("Monday").iso8601, "lunch_dish_id" => dish_a.id, "dinner_dish_id" => dish_b.id },
        { "day" => "Tuesday", "date" => target_week.date_for_weekday("Tuesday").iso8601, "lunch_dish_id" => dish_b.id, "dinner_dish_id" => dish_a.id }
      ],
      rationale: "Menú equilibrado para la semana."
    )
  end

  describe "#approve!" do
    it "applies the draft with optional owner overrides atomically and marks the run approved" do
      overrides = {
        "Monday" => { "lunch_dish_id" => dish_a.id.to_s, "dinner_dish_id" => dish_c.id.to_s }
      }

      result = described_class.new.approve!(agent_run: agent_run, plan_overrides: overrides)

      expect(result).to be true
      agent_run.reload
      expect(agent_run.approved?).to be true
      expect(agent_run.approved_at).to be_present

      monday = MealPlan.find_by!(date: target_week.date_for_weekday("Monday"))
      tuesday = MealPlan.find_by!(date: target_week.date_for_weekday("Tuesday"))
      expect(monday.lunch_dish_id).to eq(dish_a.id)
      expect(monday.dinner_dish_id).to eq(dish_c.id)
      expect(tuesday.lunch_dish_id).to eq(dish_b.id)
      expect(tuesday.dinner_dish_id).to eq(dish_a.id)
    end

    it "rolls back cleanly and leaves status awaiting_approval when an invalid dish ID is provided" do
      overrides = {
        "Monday" => { "lunch_dish_id" => "999999", "dinner_dish_id" => dish_b.id.to_s }
      }

      expect {
        result = described_class.new.approve!(agent_run: agent_run, plan_overrides: overrides)
        expect(result).to be false
      }.not_to change(MealPlan, :count)

      expect(agent_run.reload.awaiting_approval?).to be true
      expect(agent_run.approved_at).to be_nil
    end

    it "refuses to approve a run that is not awaiting_approval" do
      agent_run.update!(status: "discarded")

      expect {
        expect(described_class.new.approve!(agent_run: agent_run)).to be false
      }.not_to change(MealPlan, :count)
    end

    it "preserves existing weekend MealPlans when approving a weekdays-only draft with blank weekend overrides" do
      saturday_date = target_week.date_for_weekday("Saturday")
      sunday_date = target_week.date_for_weekday("Sunday")
      MealPlan.create!(date: saturday_date, lunch_dish: dish_c, dinner_dish: dish_a)
      MealPlan.create!(date: sunday_date, lunch_dish: dish_b, dinner_dish: dish_c)

      agent_run.update!(parameters: AgentRun::DEFAULT_PARAMETERS.merge("days_scope" => "weekdays"))

      overrides = {
        "Monday" => { "lunch_dish_id" => dish_a.id.to_s, "dinner_dish_id" => dish_b.id.to_s },
        "Saturday" => { "lunch_dish_id" => "", "dinner_dish_id" => "" },
        "Sunday" => { "lunch_dish_id" => "", "dinner_dish_id" => "" }
      }

      expect(described_class.new.approve!(agent_run: agent_run, plan_overrides: overrides)).to be true

      expect(MealPlan.find_by!(date: saturday_date).lunch_dish_id).to eq(dish_c.id)
      expect(MealPlan.find_by!(date: sunday_date).dinner_dish_id).to eq(dish_c.id)
    end
  end

  describe "#discard!" do
    it "marks an awaiting_approval run as discarded without writing to meal_plans" do
      expect {
        expect(described_class.new.discard!(agent_run: agent_run)).to be true
      }.not_to change(MealPlan, :count)

      agent_run.reload
      expect(agent_run.discarded?).to be true
      expect(agent_run.discarded_at).to be_present
    end
  end
end
