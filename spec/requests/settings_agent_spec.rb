require "rails_helper"

RSpec.describe "Settings Agent Tab (Variant 2) & Scheduled Origin Banner", type: :request do
  include ActiveJob::TestHelper

  let(:upcoming_week) { PlanningWeek.upcoming }
  let!(:dish) { Dish.create!(name: "Pollo guisado", categories: [ "Lunch" ]) }

  before do
    ActiveJob::Base.queue_adapter = :test
    clear_enqueued_jobs
    HouseholdSetting.current.update!(auto_plan_enabled: true)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("GEMINI_API_KEY").and_return("test-gemini-key")
  end

  describe "guest access boundary", :unauthenticated do
    it "redirects unauthenticated guests away from /settings?tab=agent and agent actions" do
      get settings_path(tab: "agent")
      expect(response).to redirect_to(new_session_path)

      patch update_agent_settings_path, params: { household_setting: { auto_plan_enabled: "0" } }
      expect(response).to redirect_to(new_session_path)

      expect {
        post enqueue_agent_settings_path
      }.not_to have_enqueued_job(WeeklyPlannerJob)
      expect(response).to redirect_to(new_session_path)
    end

    it "never shows the scheduled pending draft banner to guests on /" do
      AgentRun.create!(
        trigger: "scheduled",
        status: "awaiting_approval",
        target_week_key: upcoming_week.key
      )

      get root_path
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(I18n.t("agent_runs.banner.scheduled_badge"))
    end
  end

  describe "GET /settings?tab=agent" do
    it "renders the Agent tab with live quota guard status, filterable history, and eval summary" do
      AgentRun.create!(
        trigger: "scheduled",
        status: "skipped",
        skip_reason: "week_already_planned",
        target_week_key: upcoming_week.previous.key,
        rationale: I18n.t("agent_runs.skip_reasons.week_already_planned")
      )

      get settings_path(tab: "agent", status: "skipped")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("settings.agent.title"))
      expect(response.body).to include(I18n.t("settings.agent.guard_ready_badge"))
      expect(response.body).to include(I18n.t("agent_runs.statuses.skipped"))
      expect(response.body).to include(I18n.t("agent_runs.triggers.scheduled"))
    end

    it "renders the empty eval guidance using a <code> tag without literal backticks" do
      allow(Agents::Evals::SuiteRunner).to receive(:load_latest_report).and_return(nil)

      get settings_path(tab: "agent")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('<code class="settings-agent-code">bin/rails agent:eval</code>')
      expect(response.body).not_to include("`bin/rails agent:eval`")
    end
  end

  describe "PATCH /settings/agent" do
    it "toggles HouseholdSetting#auto_plan_enabled via Rails 8 params.expect" do
      patch update_agent_settings_path, params: { household_setting: { auto_plan_enabled: "0" } }

      expect(response).to redirect_to(settings_path(tab: "agent"))
      expect(HouseholdSetting.current.reload.auto_plan_enabled?).to be false
      expect(flash[:notice]).to eq(I18n.t("settings.agent.paused_notice"))
    end

    it "returns unprocessable_content when auto_plan_enabled is blank instead of raising a DB error" do
      patch update_agent_settings_path, params: { household_setting: { auto_plan_enabled: "" } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(HouseholdSetting.current.reload.auto_plan_enabled?).to be true
    end
  end

  describe "POST /settings/agent/enqueue" do
    it "enqueues WeeklyPlannerJob when the upcoming week is clear" do
      expect {
        post enqueue_agent_settings_path
      }.to have_enqueued_job(WeeklyPlannerJob).with(
        week_key: upcoming_week.key,
        force_when_disabled: true
      )

      expect(response).to redirect_to(settings_path(tab: "agent"))
      expect(flash[:notice]).to include(upcoming_week.formatted_range)
    end

    it "protects quota and does not enqueue WeeklyPlannerJob when the upcoming week already has meals" do
      MealPlan.create!(date: upcoming_week.start_date, lunch_dish: dish)

      expect {
        post enqueue_agent_settings_path
      }.not_to have_enqueued_job(WeeklyPlannerJob)

      expect(response).to redirect_to(settings_path(tab: "agent"))
      expect(flash[:alert]).to eq(I18n.t("agent_runs.skip_reasons.week_already_planned"))
    end
  end

  describe "Calendar pending draft origin badge" do
    it "displays the automatic origin badge for scheduled awaiting_approval runs on /" do
      AgentRun.create!(
        trigger: "scheduled",
        status: "awaiting_approval",
        target_week_key: upcoming_week.key
      )

      get root_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("agent_runs.banner.scheduled_badge"))

      css = Rails.root.join("app/assets/stylesheets/application.css").read
      pending_title_block = css[/^\.agent-pending-title\s*\{[^}]*\}/]
      origin_badge_block = css[/^\.agent-origin-badge\s*\{[^}]*\}/]
      expect(pending_title_block).to include("display: flex;")
      expect(pending_title_block).to include("flex-wrap: wrap;")
      expect(pending_title_block).to include("gap: 0.4rem;")
      expect(origin_badge_block).not_to include("margin-left:")
    end
  end
end
