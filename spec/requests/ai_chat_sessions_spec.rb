require 'rails_helper'

RSpec.describe "AiChatSessions & 3-Phase Conversational Copilot", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:dish1) { Dish.create!(name: "Milanesa de pollo", category: "Lunch") }
  let!(:dish2) { Dish.create!(name: "Ensalada César", category: "Dinner") }

  describe "GET /ai_chat" do
    it "renders the dedicated 3-phase AI chat workspace and pre-targets ?week= during discussing phase" do
      travel_to Date.new(2026, 11, 30) do
        get ai_chat_path(week: "2026-W50")
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("ai-chat-page")
        expect(response.body).to include("ai-copilot-panel")
        expect(response.body).to include("copilot-params-disclosure")
        expect(response.body).to include("copilot-params-summary")
        expect(response.body).to include(I18n.t("ai_chat_sessions.phase_step_discuss"))
        expect(AiChatSession.last.week_start_date).to eq(Date.new(2026, 12, 7))
      end
    end

    it "does not overwrite week_start_date from ?week= when a proposed plan is active" do
      proposed_session = AiChatSession.create!(
        title: "Con propuesta",
        phase: "proposed",
        week_start_date: Date.new(2026, 11, 30),
        proposed_plan: [ { "day" => "Monday", "lunch_dish_id" => dish1.id } ]
      )
      patch switch_ai_chat_session_path(proposed_session)

      get ai_chat_path(week: "2026-W50")
      expect(response).to have_http_status(:ok)
      expect(proposed_session.reload.week_start_date).to eq(Date.new(2026, 11, 30))
    end
  end

  describe "POST /ai_chat_sessions" do
    it "creates a new chat session initialized in discussing phase with default_for_planning week" do
      travel_to Date.new(2026, 12, 5) do # Saturday -> upcoming week 2026-W50 (starts 2026-12-07)
        expect {
          post ai_chat_sessions_path
        }.to change(AiChatSession, :count).by(1)

        expect(response).to redirect_to(ai_chat_path)
        created = AiChatSession.last
        expect(created.week_start_date).to eq(Date.new(2026, 12, 7))
        expect(created.discussing?).to be true
      end
    end
  end

  describe "POST /ai_chat_sessions/:ai_chat_session_id/ai_chat_messages (Phase 1 discussing)" do
    let!(:chat_session) { AiChatSession.create!(title: "Sesión Activa", week_start_date: Date.new(2026, 11, 30)) }

    it "conducts a Phase 1 turn, renders shortlist chips and ready generate CTA, and never writes proposed_plan" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_discussion_response).and_return({
        reply: "¡Buenísimo! Anoté Milanesa de pollo. ¿Algún antojo para las cenas?",
        new_dishes: [],
        shortlisted_dish_ids: [ dish1.id ],
        shortlisted_new_dish_names: [],
        ready_to_generate: true
      })

      expect {
        post ai_chat_session_ai_chat_messages_path(chat_session), params: {
          ai_chat_message: {
            content: "Quiero milanesa de pollo esta semana",
            days_scope: "weekdays",
            include_lunch: "1",
            include_dinner: "1",
            avoid_repetition: "1",
            target_week: "2026-W50"
          }
        }
      }.to change(AiChatMessage, :count).by(2)

      chat_session.reload
      expect(chat_session.week_start_date).to eq(Date.new(2026, 12, 7))
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.ready_to_generate?).to be true

      expect(response).to redirect_to(ai_chat_path)
      follow_redirect!
      expect(response.body).to include("¡Buenísimo! Anoté Milanesa de pollo.")
      expect(response.body).to include(I18n.t("ai_chat_sessions.shortlist_title"))
      expect(response.body).to include("Milanesa de pollo")
      expect(response.body).to include("btn-generate-ready")
      expect(response.body).not_to include("🚫 Sin calendario")
    end
  end

  describe "DELETE /ai_chat_sessions/:id/remove_shortlist_item" do
    let!(:chat_session) do
      AiChatSession.create!(
        title: "Con shortlist",
        shortlist: [
          { "dish_id" => dish1.id, "name" => "Milanesa de pollo" },
          { "dish_id" => nil, "name" => "Tacos de pescado" }
        ]
      )
    end

    it "removes the matching shortlist item and redirects to the copilot panel" do
      delete remove_shortlist_item_ai_chat_session_path(chat_session), params: { name: "Tacos de pescado" }
      expect(response).to redirect_to(ai_chat_path)
      expect(chat_session.reload.shortlist).to eq([
        { "dish_id" => dish1.id, "name" => "Milanesa de pollo" }
      ])
    end
  end

  describe "POST /ai_chat_sessions/:id/generate_menu (Phase 2)" do
    let!(:chat_session) do
      AiChatSession.create!(
        title: "Listo para generar",
        week_start_date: Date.new(2026, 12, 7),
        shortlist: [ { "dish_id" => dish1.id, "name" => dish1.name } ],
        ready_to_generate: true
      )
    end

    it "transitions to proposed phase and renders the editable review grid with back-to-discussion outside the apply form" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_plan_response).and_return({
        reply: "Aquí tienes tu menú de la semana.",
        new_dishes: [
          {
            "name" => "Tacos de pollo",
            "categories" => [ "Dinner" ],
            "ingredients" => [
              { "name" => "Tortillas", "supermarket_section" => "Panadería", "suggested_quantity" => "4 unidades" }
            ]
          }
        ],
        meal_plan: [
          { "day" => "Monday", "lunch_dish_id" => dish1.id, "dinner_new_dish_name" => "Tacos de pollo" }
        ]
      })

      post generate_menu_ai_chat_session_path(chat_session)

      expect(response).to redirect_to(ai_chat_path)
      expect(chat_session.reload.proposed?).to be true
      expect(chat_session.ready_to_generate?).to be false

      follow_redirect!
      expect(response.body).to include('name="plan_overrides[Monday][lunch_dish_id]"')
      expect(response.body).to include('name="plan_overrides[Monday][dinner_dish_id]"')
      expect(response.body).to include('value="new:Tacos de pollo"')
      expect(response.body).to include(I18n.t("ai_chat_sessions.back_to_discussion_button"))

      doc = Nokogiri::HTML(response.body)
      expect(doc.css("form form")).to be_empty
    end
  end

  describe "PATCH /ai_chat_sessions/:id/back_to_discussion" do
    let!(:chat_session) do
      AiChatSession.create!(
        title: "Propuesta activa",
        phase: "proposed",
        shortlist: [ { "dish_id" => dish1.id, "name" => dish1.name } ],
        proposed_plan: [ { "day" => "Monday", "lunch_dish_id" => dish1.id } ]
      )
    end

    it "returns the session to discussing phase while keeping shortlist" do
      patch back_to_discussion_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(ai_chat_path)

      chat_session.reload
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.shortlist.size).to eq(1)
    end
  end

  describe "POST /ai_chat_sessions/:id/apply" do
    let!(:chat_session) do
      AiChatSession.create!(
        title: "Sesión con Propuesta",
        phase: "proposed",
        week_start_date: Date.new(2026, 12, 7),
        proposed_plan: [
          { "day" => "Monday", "lunch_dish_id" => dish1.id, "dinner_dish_id" => dish2.id }
        ]
      )
    end

    it "loads the proposed plan into the session target week and redirects to that week in week view" do
      post apply_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(root_path(view: "week", week: "2026-W50"))
      expect(flash[:notice]).to eq(I18n.t("ai_chat_sessions.controller.applied"))

      plan = MealPlan.find_by!(date: Date.new(2026, 12, 7))
      expect(plan.lunch_dish).to eq(dish1)
      expect(plan.dinner_dish).to eq(dish2)
      expect(chat_session.reload.applied?).to be true
      expect(chat_session.discussing?).to be true
    end

    it "applies editable plan_overrides including new:<name> and blank slots alongside dish_overrides" do
      session_with_new_dish = AiChatSession.create!(
        title: "Sesión con Plato Nuevo",
        phase: "proposed",
        week_start_date: PlanningWeek.current.start_date,
        proposed_dishes: [
          {
            "name" => "Arepas con perico",
            "category" => "Breakfast",
            "ingredients" => [
              { "name" => "Harina de maíz", "supermarket_section" => "Víveres", "suggested_quantity" => "300g" },
              { "name" => "Huevos", "supermarket_section" => "Lácteos", "suggested_quantity" => "4 unidades" }
            ]
          }
        ],
        proposed_plan: [
          { "day" => "Friday", "lunch_dish_id" => dish1.id, "dinner_dish_id" => dish2.id }
        ]
      )

      expect {
        post apply_ai_chat_session_path(session_with_new_dish), params: {
          dish_overrides: {
            "0" => {
              included: "1",
              name: "Arepas con perico",
              category: "Breakfast",
              ingredients: {
                "0" => { included: "1", name: "Harina de maíz", supermarket_section: "Víveres", suggested_quantity: "500g" },
                "1" => { included: "0", name: "Huevos", supermarket_section: "Lácteos", suggested_quantity: "4 unidades" }
              }
            }
          },
          plan_overrides: {
            "Friday" => {
              lunch_dish_id: dish2.id.to_s,
              dinner_dish_id: "new:Arepas con perico"
            }
          }
        }
      }.to change(Dish, :count).by(1).and change(Ingredient, :count).by(1)

      new_dish = Dish.find_by!(name: "Arepas con perico")
      expect(new_dish.dish_ingredients.first.suggested_quantity).to eq("500g")
      friday = MealPlan.find_by!(date: session_with_new_dish.target_week.date_for_weekday("Friday"))
      expect(friday.lunch_dish).to eq(dish2)
      expect(friday.dinner_dish).to eq(new_dish)
    end

    it "saves proposed_dishes during discussing phase without touching MealPlan and redirects to chat" do
      dish_only_session = AiChatSession.create!(
        title: "Solo platos nuevos",
        phase: "discussing",
        proposed_dishes: [
          {
            "name" => "Sopa de lentejas",
            "categories" => [ "Lunch", "Dinner" ],
            "ingredients" => [
              { "name" => "Lentejas", "supermarket_section" => "Víveres", "suggested_quantity" => "300g" }
            ]
          }
        ],
        proposed_plan: []
      )

      post apply_ai_chat_session_path(dish_only_session), params: {
        dish_overrides: {
          "0" => {
            included: "1",
            name: "Sopa de lentejas",
            categories: [ "Lunch", "Dinner" ],
            ingredients: {
              "0" => { included: "1", name: "Lentejas", supermarket_section: "Víveres", suggested_quantity: "300g" }
            }
          }
        }
      }

      expect(response).to redirect_to(ai_chat_path)
      expect(Dish.find_by!(name: "Sopa de lentejas").categories).to eq([ "Lunch", "Dinner" ])
      dish_only_session.reload
      expect(dish_only_session.discussing?).to be true
      expect(dish_only_session.proposed_dishes).to eq([])
      expect(dish_only_session.proposed_plan).to eq([])
    end
  end

  describe "DELETE /ai_chat_sessions/:id" do
    let!(:chat_session) { AiChatSession.create!(title: "Sesión Temporal") }

    it "deletes the chat session and redirects to root" do
      expect {
        delete ai_chat_session_path(chat_session)
      }.to change(AiChatSession, :count).by(-1)

      expect(response).to redirect_to(ai_chat_path)
    end
  end

  describe "Guest access protection", unauthenticated: true do
    let!(:chat_session) { AiChatSession.create!(title: "Sesión Privada", phase: "proposed") }

    it "redirects unauthenticated guests to login for GET /ai_chat and all phase transition and shortlist endpoints" do
      get ai_chat_path
      expect(response).to redirect_to(new_session_path)

      post generate_menu_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)

      patch back_to_discussion_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)

      delete remove_shortlist_item_ai_chat_session_path(chat_session), params: { name: "Milanesa de pollo" }
      expect(response).to redirect_to(new_session_path)

      post apply_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)
    end
  end
end
