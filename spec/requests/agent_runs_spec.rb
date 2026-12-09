require "rails_helper"

RSpec.describe "AgentRuns", type: :request do
  let(:target_week) { PlanningWeek.parse_strict("2026-W50") }
  let!(:dish_a) { Dish.create!(name: "Pollo guisado", categories: [ "Lunch", "Dinner" ]) }
  let!(:dish_b) { Dish.create!(name: "Arepa con queso", categories: [ "Dinner" ]) }

  let!(:pending_run) do
    run = AgentRun.create!(
      trigger: "manual",
      status: "awaiting_approval",
      target_week_key: target_week.key,
      week_start_date: target_week.start_date,
      llm_model: "gemini-2.5-flash",
      duration_ms: 4200,
      input_tokens: 950,
      output_tokens: 210,
      steps_count: 2,
      draft_plan: [
        { "day" => "Monday", "date" => target_week.date_for_weekday("Monday").iso8601, "lunch_dish_id" => dish_a.id, "dinner_dish_id" => dish_b.id }
      ],
      rationale: "Usamos pollo disponible en nevera y evitamos repeticiones.",
      validation_summary: {
        "valid" => true,
        "errors" => [],
        "warnings" => [],
        "stats" => { "planned_slots" => 2, "pantry_ingredients_used" => 3, "stale_perishables_used" => 1, "defrost_days" => [] }
      },
      shopping_preview: {
        "items_to_buy_count" => 4,
        "already_in_stock_count" => 3,
        "reused_from_pantry" => [ "Pechuga de pollo" ]
      }
    )
    run.agent_steps.create!(
      step_number: 1,
      tool_name: "get_pantry_inventory",
      result_summary: "3 en casa, 0 por agotarse.",
      duration_ms: 15,
      status: "ok"
    )
    run.agent_steps.create!(
      step_number: 2,
      tool_name: "save_weekly_draft",
      result_summary: "Borrador guardado.",
      duration_ms: 25,
      self_correction: true,
      status: "ok"
    )
    run
  end

  describe "Authenticated owner flows" do
    it "lists agent runs on GET /agent_runs" do
      get agent_runs_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(target_week.key)
      expect(response.body).to include(I18n.t("agent_runs.index.title"))
    end

    it "renders Variant 2 split draft & inspector view on GET /agent_runs/:id" do
      get agent_run_path(pending_run)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Pollo guisado")
      expect(response.body).to include("Arepa con queso")
      expect(response.body).to include("get_pantry_inventory")
      expect(response.body).to include("save_weekly_draft")
      expect(response.body).to include(I18n.t("agent_runs.show.approve_button"))
      expect(response.body).to include(I18n.t("agent_runs.show.self_correction_badge"))
    end

    it "launches Agents::Runner on POST /agent_runs and redirects to the new run" do
      new_run = AgentRun.create!(
        trigger: "manual",
        status: "awaiting_approval",
        target_week_key: target_week.key,
        week_start_date: target_week.start_date
      )
      runner_double = instance_double(Agents::Runner)
      allow(Agents::Runner).to receive(:new).and_return(runner_double)
      allow(runner_double).to receive(:run!).and_return(new_run)

      post agent_runs_path, params: {
        agent_run: {
          target_week_key: target_week.key,
          goal_prompt: "Prioriza lo fresco",
          days_scope: "full_week",
          prioritize_pantry: "1"
        }
      }

      expect(response).to redirect_to(agent_run_path(new_run))
    end

    it "redirects cleanly with already_running alert when another run is actively running for the same week" do
      AgentRun.create!(
        trigger: "scheduled",
        status: "running",
        target_week_key: target_week.key,
        week_start_date: target_week.start_date
      )

      post agent_runs_path, params: {
        agent_run: {
          target_week_key: target_week.key,
          days_scope: "full_week"
        }
      }

      expect(response).to redirect_to(agent_runs_path(week: target_week.key))
      expect(flash[:alert]).to eq(I18n.t("agent_runs.skip_reasons.already_running"))
    end

    it "recovers a stale running run older than 15 minutes before launching a manual run" do
      stale = AgentRun.create!(
        trigger: "manual",
        status: "running",
        target_week_key: target_week.key,
        week_start_date: target_week.start_date,
        created_at: 20.minutes.ago,
        updated_at: 20.minutes.ago
      )
      new_run = AgentRun.create!(
        trigger: "manual",
        status: "awaiting_approval",
        target_week_key: target_week.key,
        week_start_date: target_week.start_date
      )
      runner_double = instance_double(Agents::Runner)
      allow(Agents::Runner).to receive(:new).and_return(runner_double)
      allow(runner_double).to receive(:run!).and_return(new_run)

      post agent_runs_path, params: { agent_run: { target_week_key: target_week.key } }

      expect(stale.reload.status).to eq("failed")
      expect(response).to redirect_to(agent_run_path(new_run))
    end

    it "approves and applies a draft with optional edits on POST /agent_runs/:id/approve" do
      post approve_agent_run_path(pending_run), params: {
        plan_overrides: {
          "Monday" => { lunch_dish_id: dish_b.id, dinner_dish_id: dish_a.id }
        }
      }

      expect(response).to redirect_to(root_path(view: "week", week: target_week.key))
      expect(pending_run.reload.approved?).to be true
      monday = MealPlan.find_by!(date: target_week.date_for_weekday("Monday"))
      expect(monday.lunch_dish_id).to eq(dish_b.id)
      expect(monday.dinner_dish_id).to eq(dish_a.id)
    end

    it "discards a draft on DELETE /agent_runs/:id/discard without modifying meal_plans" do
      expect {
        delete discard_agent_run_path(pending_run)
      }.not_to change(MealPlan, :count)

      expect(response).to redirect_to(root_path)
      expect(pending_run.reload.discarded?).to be true
    end

    it "displays the pending draft notification banner on GET / for authenticated owner" do
      get root_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("agent-pending-banner")
      expect(response.body).to include(agent_run_path(pending_run))
      expect(response.body).not_to include("btn-primary agent-pending-cta")
    end

    it "renders weekdays-only rows for weekdays scope, custom week option on index, and running state on show" do
      pending_run.update!(parameters: AgentRun::DEFAULT_PARAMETERS.merge("days_scope" => "weekdays"))
      get agent_run_path(pending_run)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("agent_runs.show.draft_title_weekdays"))
      expect(response.body).not_to include("plan_overrides[Saturday]")
      expect(response.body).not_to include("btn-primary")

      get agent_runs_path(week: "2027-W05")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("2027-W05")
      expect(response.body).not_to include("btn-primary")

      running_run = AgentRun.create!(
        trigger: "manual",
        status: "running",
        target_week_key: target_week.key,
        week_start_date: target_week.start_date
      )
      get agent_run_path(running_run)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("agent_runs.show.running_title"))
    end

    it "renders skipped run detail with an explicit action wrapper and non-overlapping Biteclub CSS" do
      skipped_run = AgentRun.create!(
        trigger: "scheduled",
        status: "skipped",
        skip_reason: "week_already_planned",
        target_week_key: target_week.key,
        week_start_date: target_week.start_date
      )

      get agent_run_path(skipped_run)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("agent_runs.show.skipped_title"))
      expect(response.body).to include(I18n.t("agent_runs.skip_reasons.week_already_planned"))
      expect(response.body).to include("agent-skipped-actions")
      expect(response.body).to include(I18n.t("agent_runs.show.back_to_agent_settings"))

      css = Rails.root.join("app/assets/stylesheets/application.css").read
      btn_secondary_block = css[/^\.btn-secondary\s*\{[^}]*\}/]
      btn_action_block = css[/^\.btn-action\s*\{[^}]*\}/]
      expect(btn_secondary_block).to include("display: inline-flex;")
      expect(btn_secondary_block).to include("font-size: 0.9rem;")
      expect(btn_secondary_block).to include("line-height: 1.2;")
      expect(btn_action_block).to include("font-size: 0.9rem;")
      expect(btn_action_block).to include("line-height: 1.2;")
      expect(css).to match(/^\.agent-skipped-actions\s*\{[^}]*margin-top:\s*0\.85rem;/m)
    end
  end

  describe "Guest access protection", unauthenticated: true do
    it "redirects guests from all agent_runs endpoints without mutating the database" do
      get agent_runs_path
      expect(response).to redirect_to(new_session_path)

      get agent_run_path(pending_run)
      expect(response).to redirect_to(new_session_path)

      expect {
        post agent_runs_path, params: { agent_run: { target_week_key: target_week.key } }
      }.not_to change(AgentRun, :count)
      expect(response).to redirect_to(new_session_path)

      expect {
        post approve_agent_run_path(pending_run)
      }.not_to change(MealPlan, :count)
      expect(response).to redirect_to(new_session_path)

      delete discard_agent_run_path(pending_run)
      expect(response).to redirect_to(new_session_path)
      expect(pending_run.reload.awaiting_approval?).to be true
    end

    it "never shows the pending draft banner on GET / for unauthenticated guests" do
      get root_path
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("agent-pending-banner")
      expect(response.body).not_to include(agent_run_path(pending_run))
    end
  end
end
