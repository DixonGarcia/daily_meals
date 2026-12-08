require "rails_helper"

RSpec.describe Agents::Runner do
  let(:target_week) { PlanningWeek.parse_strict("2026-W50") }

  let!(:chicken) do
    Ingredient.create!(
      name: "Pechuga de pollo",
      supermarket_section: "Carnicería",
      stock_status: "in_stock",
      stock_quantity: "500g",
      stock_updated_at: 1.day.ago
    )
  end

  let!(:dish_a) do
    d = Dish.create!(name: "Pollo guisado", categories: [ "Lunch", "Dinner" ])
    DishIngredient.create!(dish: d, ingredient: chicken, suggested_quantity: "150g")
    d
  end

  let!(:dish_b) do
    Dish.create!(name: "Arepa con queso", categories: [ "Dinner" ])
  end

  def valid_plan_entries
    MealPlan::DAYS_OF_WEEK.map do |day|
      { "day" => day, "lunch_dish_id" => dish_a.id, "dinner_dish_id" => dish_b.id }
    end
  end

  it "runs a bounded tool-calling loop, tracks self-correction, and saves awaiting_approval draft without touching meal_plans" do
    adapter = instance_double(Agents::GeminiAdapter, provider_name: "gemini")

    # Turn 1: inspect pantry & catalog
    turn_1 = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [
        { name: "get_pantry_inventory", args: {}, thought_signature: "sig-1" },
        { name: "search_dishes", args: {}, thought_signature: nil }
      ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "get_pantry_inventory", "args" => {} }, "thoughtSignature" => "sig-1" } ] },
      usage: { input_tokens: 300, output_tokens: 60 }
    }

    # Turn 2: validate an invalid plan (triggers validation warning)
    turn_2 = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [
        { name: "validate_plan", args: { "proposed_plan" => [ { "day" => "Monday", "lunch_dish_id" => 999_999 } ] }, thought_signature: nil }
      ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "validate_plan", "args" => {} } } ] },
      usage: { input_tokens: 450, output_tokens: 90 }
    }

    # Turn 3: self-corrects and saves valid draft
    turn_3 = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [
        {
          name: "save_weekly_draft",
          args: {
            "week" => target_week.key,
            "plan" => valid_plan_entries,
            "rationale" => "Menú semanal optimizado usando el pollo disponible en despensa."
          },
          thought_signature: nil
        }
      ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "save_weekly_draft", "args" => {} } } ] },
      usage: { input_tokens: 500, output_tokens: 120 }
    }

    allow(adapter).to receive(:chat_with_tools).and_return(turn_1, turn_2, turn_3)

    run = nil
    expect {
      run = described_class.new(adapter: adapter).run!(
        target_week: target_week,
        goal_prompt: "Prioriza el pollo de la nevera"
      )
    }.not_to change(MealPlan, :count)

    expect(run.status).to eq("awaiting_approval")
    expect(run.llm_model).to eq("gemini-2.5-flash")
    expect(run.input_tokens).to eq(1250)
    expect(run.output_tokens).to eq(270)
    expect(run.steps_count).to eq(4)
    expect(run.self_corrected?).to be true
    expect(run.agent_steps.find_by(tool_name: "save_weekly_draft").self_correction?).to be true
    expect(run.draft_plan.size).to eq(7)
    expect(run.rationale).to include("pollo disponible")
  end

  it "stops at MAX_STEPS and marks the run as failed when no draft is saved" do
    adapter = instance_double(Agents::GeminiAdapter, provider_name: "gemini")
    loop_turn = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [ { name: "get_pantry_inventory", args: {}, thought_signature: nil } ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "get_pantry_inventory", "args" => {} } } ] },
      usage: { input_tokens: 100, output_tokens: 20 }
    }
    allow(adapter).to receive(:chat_with_tools).and_return(loop_turn)

    run = described_class.new(adapter: adapter).run!(target_week: target_week)

    expect(run.status).to eq("failed")
    expect(run.steps_count).to eq(described_class::MAX_STEPS)
    expect(run.error_message).to be_present
  end

  it "marks the run as failed gracefully on GeminiClient::ApiError while preserving prior turn metrics" do
    adapter = instance_double(Agents::GeminiAdapter, provider_name: "gemini")
    turn_1 = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [ { name: "get_pantry_inventory", args: {}, thought_signature: nil } ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "get_pantry_inventory", "args" => {} } } ] },
      usage: { input_tokens: 220, output_tokens: 45 }
    }
    call_count = 0
    allow(adapter).to receive(:chat_with_tools) do
      call_count += 1
      raise GeminiClient::ApiError, "Gemini API returned HTTP 503" if call_count > 1

      turn_1
    end

    run = described_class.new(adapter: adapter).run!(target_week: target_week)

    expect(run.status).to eq("failed")
    expect(run.error_message).to include("503")
    expect(run.llm_model).to eq("gemini-2.5-flash")
    expect(run.input_tokens).to eq(220)
    expect(run.output_tokens).to eq(45)
    expect(run.duration_ms).to be >= 0
  end

  it "preserves self_correction tracking across intermediate read tools and sanitizes unexpected StandardError" do
    adapter = instance_double(Agents::GeminiAdapter, provider_name: "gemini")
    turn_1 = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [
        { name: "validate_plan", args: { "proposed_plan" => [ { "day" => "Monday", "lunch_dish_id" => 999_999 } ] }, thought_signature: nil }
      ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "validate_plan", "args" => {} } } ] },
      usage: { input_tokens: 100, output_tokens: 30 }
    }
    turn_2 = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [
        { name: "get_pantry_inventory", args: {}, thought_signature: nil }
      ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "get_pantry_inventory", "args" => {} } } ] },
      usage: { input_tokens: 110, output_tokens: 25 }
    }
    turn_3 = {
      model: "gemini-2.5-flash",
      text: "",
      function_calls: [
        {
          name: "save_weekly_draft",
          args: { "week" => target_week.key, "plan" => valid_plan_entries, "rationale" => "Corregido." },
          thought_signature: nil
        }
      ],
      raw_model_content: { "role" => "model", "parts" => [ { "functionCall" => { "name" => "save_weekly_draft", "args" => {} } } ] },
      usage: { input_tokens: 150, output_tokens: 40 }
    }
    allow(adapter).to receive(:chat_with_tools).and_return(turn_1, turn_2, turn_3)

    run = described_class.new(adapter: adapter).run!(target_week: target_week)
    expect(run.awaiting_approval?).to be true
    expect(run.agent_steps.find_by(tool_name: "save_weekly_draft").self_correction?).to be true

    failing_adapter = instance_double(Agents::GeminiAdapter, provider_name: "gemini")
    allow(failing_adapter).to receive(:chat_with_tools).and_raise(RuntimeError, "internal SQL leak")
    failed_run = described_class.new(adapter: failing_adapter).run!(target_week: target_week)
    expect(failed_run.failed?).to be true
    expect(failed_run.error_message).to eq(I18n.t("agent_runs.errors.unexpected"))
    expect(failed_run.error_message).not_to include("SQL leak")
  end

  it "marks the run as failed if ActiveRecord::RecordNotUnique occurs after AgentRun creation" do
    adapter = instance_double(Agents::GeminiAdapter, provider_name: "gemini")
    allow(adapter).to receive(:chat_with_tools).and_raise(ActiveRecord::RecordNotUnique, "duplicate step")

    failed_run = described_class.new(adapter: adapter).run!(target_week: target_week)

    expect(failed_run).to be_failed
    expect(failed_run.error_message).to eq(I18n.t("agent_runs.errors.unexpected"))
  end
end
