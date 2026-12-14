require 'rails_helper'

RSpec.describe "AiChatSessions & 3-Phase Conversational Copilot", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:dish1) { Dish.create!(name: "Milanesa de pollo", category: "Lunch") }
  let!(:dish2) { Dish.create!(name: "Ensalada César", category: "Dinner") }

  describe "GET /ai_chat" do
    it "renders the conversational AI chat workspace without legacy 3-phase controls and pre-targets ?week=" do
      travel_to Date.new(2026, 11, 30) do
        get ai_chat_path(week: "2026-W50")
        expect(response).to have_http_status(:ok)

        doc = Nokogiri::HTML(response.body)
        expect(doc.at_css(".ai-chat-page")).to be_present
        expect(doc.at_css("#ai-copilot-panel")).to be_present
        expect(doc.at_css(".copilot-mode-switcher")).to be_present
        expect(doc.at_css("#copilot-more-menu")).to be_present
        expect(doc.at_css("#copilot-chat-form")).to be_present
        expect(doc.css("form form")).to be_empty

        expect(doc.at_css(".copilot-phase-bar")).to be_nil
        expect(doc.at_css(".copilot-params-disclosure")).to be_nil
        expect(doc.at_css(".copilot-params-summary")).to be_nil
        expect(doc.at_css("#copilot-generate-btn")).to be_nil
        expect(doc.at_css(".copilot-shortlist-box")).to be_nil
        expect(doc.at_css(".copilot-back-discussion-bar")).to be_nil
        expect(doc.at_css(".proposed-menu-preview")).to be_nil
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

    it "renders the conversation history modal with past sessions, message counts, and zero nested forms" do
      older_session = AiChatSession.create!(
        title: "Plan Pasado",
        week_start_date: Date.new(2026, 11, 23),
        updated_at: 2.days.ago
      )
      older_session.ai_chat_messages.create!(role: "user", content: "Hola")
      older_session.ai_chat_messages.create!(role: "assistant", content: "¡Hola! ¿Qué cocinamos?")

      active_session = AiChatSession.create!(
        title: "Plan Actual",
        week_start_date: Date.new(2026, 11, 30),
        updated_at: 1.minute.ago
      )

      get ai_chat_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.css("form form")).to be_empty

      modal = doc.at_css("#chat-history-modal")
      expect(modal).to be_present
      expect(modal.text).to include("Plan Actual")
      expect(modal.text).to include("Plan Pasado")
      expect(modal.text).to include(I18n.t("ai_chat_sessions.history.messages_count", count: 2))
      expect(modal.text).to include(I18n.t("ai_chat_sessions.history.active_badge"))
      expect(modal.at_css("form[action='#{switch_ai_chat_session_path(older_session)}']")).to be_present
      expect(modal.at_css("form[action='#{switch_ai_chat_session_path(active_session)}']")).to be_nil
    end

    it "renders ephemeral suggestion chips when the active session has 0 messages and omits them once a message exists" do
      empty_session = AiChatSession.create!(title: "Chat Nuevo", week_start_date: Date.new(2026, 11, 30))

      get ai_chat_path
      expect(response).to have_http_status(:ok)
      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css(".copilot-suggestions-strip")).to be_present

      empty_session.ai_chat_messages.create!(role: "user", content: "Quiero pollo esta semana")

      get ai_chat_path
      expect(response).to have_http_status(:ok)
      doc_after = Nokogiri::HTML(response.body)
      expect(doc_after.at_css(".copilot-suggestions-strip")).to be_nil
    end
  end

  describe "PATCH /ai_chat_sessions/:id/switch" do
    it "switches the active conversation and redirects to ai_chat_path with notice" do
      older_session = AiChatSession.create!(title: "Conversación Anterior", updated_at: 1.day.ago)
      older_session.ai_chat_messages.create!(role: "user", content: "Mensaje histórico")
      AiChatSession.create!(title: "Conversación Reciente", updated_at: 1.minute.ago)

      patch switch_ai_chat_session_path(older_session)
      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:notice]).to eq(I18n.t("ai_chat_sessions.controller.switched"))

      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Mensaje histórico")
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

  describe "POST /ai_chat_sessions/:ai_chat_session_id/ai_chat_messages (intent-driven menu chat)" do
    let!(:chat_session) { AiChatSession.create!(title: "Sesión Activa", week_start_date: Date.new(2026, 12, 14)) }

    it "works sending ONLY ai_chat_message[content] without parameter panel inputs (ask_today)" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        fake_client = instance_double(GeminiClient)
        allow(GeminiClient).to receive(:new).and_return(fake_client)
        allow(fake_client).to receive(:generate_intent_response).and_return({
          intent: "ask_today",
          reply: "Para hoy (Lunes 14 dic) puedes preparar Milanesa de pollo o Ensalada César.",
          needs_clarification: false,
          quick_replies: [ "Milanesa de pollo", "Ensalada César" ],
          proposed_changes: [],
          new_dishes: [],
          rules: []
        })

        expect {
          post ai_chat_session_ai_chat_messages_path(chat_session), params: {
            ai_chat_message: { content: "¿Qué cocino hoy?" }
          }
        }.to change(AiChatMessage, :count).by(2)

        assistant_msg = chat_session.ai_chat_messages.last
        expect(assistant_msg.intent).to eq("ask_today")
        expect(assistant_msg.quick_replies).to eq([ "Milanesa de pollo", "Ensalada César" ])
        expect(assistant_msg.proposed_changes).to eq([])

        chat_session.reload
        expect(chat_session.discussing?).to be true
        expect(chat_session.proposed_changes).to eq([])
        expect(chat_session.effective_parameters["include_lunch"]).to be true
        expect(chat_session.effective_parameters["include_dinner"]).to be true

        expect(response).to redirect_to(ai_chat_path)
        follow_redirect!
        expect(response.body).to include("Para hoy (Lunes 14 dic) puedes preparar Milanesa de pollo")
      end
    end

    it "handles plan_slot clarification then proposal without parameter panel and applies only that slot" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        MealPlan.create!(date: Date.new(2026, 12, 15), lunch_dish: dish1, dinner_dish: nil)
        fake_client = instance_double(GeminiClient)
        allow(GeminiClient).to receive(:new).and_return(fake_client)
        allow(fake_client).to receive(:generate_intent_response).and_return(
          {
            intent: "plan_slot",
            reply: "Para el Martes 15 dic, ¿almuerzo o cena?",
            needs_clarification: true,
            quick_replies: [ "Almuerzo", "Cena" ],
            proposed_changes: [],
            new_dishes: [],
            rules: []
          },
          {
            intent: "plan_slot",
            reply: "Listo, propongo Ensalada César para la cena del Martes 15 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "dinner", "dish_id" => dish2.id }
            ],
            new_dishes: [],
            rules: []
          }
        )

        post ai_chat_session_ai_chat_messages_path(chat_session), params: {
          ai_chat_message: { content: "Ensalada César el próximo martes" }
        }
        expect(chat_session.reload.proposed_changes).to eq([])
        expect(chat_session.ai_chat_messages.last.needs_clarification?).to be true

        post ai_chat_session_ai_chat_messages_path(chat_session), params: {
          ai_chat_message: { content: "Cena" }
        }
        expect(chat_session.reload.proposed?).to be true
        expect(chat_session.proposed_changes.map { |c| c["change_id"] }).to eq([ "chg-2026-12-15-dinner" ])

        post apply_ai_chat_session_path(chat_session)
        expect(response).to redirect_to(root_path(view: "week", week: "2026-W51"))

        tuesday = MealPlan.find_by!(date: Date.new(2026, 12, 15))
        expect(tuesday.lunch_dish).to eq(dish1)
        expect(tuesday.dinner_dish).to eq(dish2)
      end
    end

    it "ignores invalid days_scope and blank boolean params without corrupting session parameters" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        fake_client = instance_double(GeminiClient)
        allow(GeminiClient).to receive(:new).and_return(fake_client)
        allow(fake_client).to receive(:generate_intent_response).and_return({
          intent: "ask_today",
          reply: "Hoy puedes cocinar Milanesa de pollo.",
          needs_clarification: false,
          quick_replies: [ "Milanesa de pollo" ],
          proposed_changes: [],
          new_dishes: [],
          rules: []
        })

        post ai_chat_session_ai_chat_messages_path(chat_session), params: {
          ai_chat_message: {
            content: "¿Qué cocino hoy?",
            days_scope: "invalid_scope",
            include_lunch: "",
            include_dinner: ""
          }
        }

        chat_session.reload
        expect(chat_session.effective_parameters["days_scope"]).to eq("weekdays")
        expect(chat_session.effective_parameters["include_lunch"]).to be true
        expect(chat_session.effective_parameters["include_dinner"]).to be true
      end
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

    it "transitions to proposed phase and renders the living proposal card with checkboxes and zero nested forms" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 7, 10, 0, 0) do
        fake_client = instance_double(GeminiClient)
        allow(GeminiClient).to receive(:new).and_return(fake_client)
        allow(fake_client).to receive(:generate_intent_response).and_return({
          intent: "plan_full_week",
          reply: "Aquí tienes tu menú de la semana para el Lunes 7 dic.",
          needs_clarification: false,
          quick_replies: [],
          new_dishes: [
            {
              "name" => "Tacos de pollo",
              "categories" => [ "Dinner" ],
              "ingredients" => [
                { "name" => "Tortillas", "supermarket_section" => "Panadería", "suggested_quantity" => "4 unidades" }
              ]
            }
          ],
          proposed_changes: [
            { "date" => "2026-12-07", "slot" => "lunch", "dish_id" => dish1.id },
            { "date" => "2026-12-07", "slot" => "dinner", "dish_id" => nil, "new_dish_name" => "Tacos de pollo" }
          ],
          rules: []
        })

        post generate_menu_ai_chat_session_path(chat_session)

        expect(response).to redirect_to(ai_chat_path)
        expect(chat_session.reload.proposed?).to be true
        expect(chat_session.ready_to_generate?).to be false
        expect(chat_session.active_proposal).to be_present

        follow_redirect!
        expect(response.body).to include('name="change_ids[]"')
        expect(response.body).to include('value="chg-2026-12-07-lunch"')
        expect(response.body).to include('value="chg-2026-12-07-dinner"')
        expect(response.body).to include("Tacos de pollo")
        expect(response.body).to include(I18n.t("ai_chat_sessions.proposals.discard_button"))

        doc = Nokogiri::HTML(response.body)
        expect(doc.css("form form")).to be_empty
        expect(doc.css(".living-proposal-card").size).to eq(1)
      end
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

    it "deletes the active chat session and redirects to ai_chat_path" do
      patch switch_ai_chat_session_path(chat_session)

      expect {
        delete ai_chat_session_path(chat_session)
      }.to change(AiChatSession, :count).by(-1)

      expect(response).to redirect_to(ai_chat_path)
    end

    it "deletes a past session from history without disturbing the active session" do
      active_session = AiChatSession.create!(title: "Sesión Activa Actual")
      active_session.ai_chat_messages.create!(role: "user", content: "Seguimos aquí")
      patch switch_ai_chat_session_path(active_session)

      expect {
        delete ai_chat_session_path(chat_session)
      }.to change(AiChatSession, :count).by(-1)

      expect(response).to redirect_to(ai_chat_path)
      follow_redirect!
      expect(response.body).to include("Seguimos aquí")
    end
  end

  describe "Guest access protection", unauthenticated: true do
    let!(:chat_session) { AiChatSession.create!(title: "Sesión Privada", phase: "proposed") }

    it "redirects unauthenticated guests to login for GET /ai_chat and all phase transition and shortlist endpoints" do
      get ai_chat_path
      expect(response).to redirect_to(new_session_path)

      post ai_chat_session_ai_chat_messages_path(chat_session), params: { ai_chat_message: { content: "¿Qué cocino hoy?" } }
      expect(response).to redirect_to(new_session_path)

      post generate_menu_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)

      patch back_to_discussion_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)

      delete remove_shortlist_item_ai_chat_session_path(chat_session), params: { name: "Milanesa de pollo" }
      expect(response).to redirect_to(new_session_path)

      post apply_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)

      patch switch_ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)

      delete ai_chat_session_path(chat_session)
      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "FEAT-19 Pantry mode isolation, voice/text turns, and apply/discard" do
    let!(:chicken) do
      Ingredient.create!(
        name: "Pechuga de pollo",
        supermarket_section: "Carnicería",
        pantry_staple: false,
        stock_status: "out_of_stock"
      )
    end
    let!(:plantain) do
      Ingredient.create!(
        name: "Plátano maduro",
        supermarket_section: "Verdulería",
        pantry_staple: false,
        stock_status: "in_stock",
        stock_quantity: "4 unidades",
        stock_updated_at: 8.days.ago
      )
    end

    it "isolates menu history from pantry sessions and switches cleanly to pantry workspace" do
      menu_session = AiChatSession.create!(title: "Menú W49", mode: "menu")
      AiChatSession.create!(title: "Despensa Privada", mode: "pantry")

      get ai_chat_path
      expect(response).to have_http_status(:ok)
      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("#chat-history-modal").text).to include(menu_session.title)
      expect(doc.at_css("#chat-history-modal").text).not_to include("Despensa Privada")

      get ai_chat_path(mode: "pantry")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("ai_chat_sessions.pantry.subtab_chat"))
      expect(response.body).to include(I18n.t("ai_chat_sessions.pantry.subtab_inventory"))
      expect(response.body).not_to include("copilot-phase-bar")

      get ai_chat_path(mode: "pantry", tab: "inventory")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Plátano maduro")
      expect(response.body).to include(I18n.t("ai_chat_sessions.pantry.stale_badge", days: 8))
    end

    it "shows persistent pending banner, applies selected changes, and discards pending changes" do
      pantry_session = AiChatSession.create!(
        title: "Despensa",
        mode: "pantry",
        pending_pantry_changes: [
          {
            "change_id" => "chg-0",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "previous_status" => "out_of_stock",
            "is_new" => false
          }
        ]
      )

      get ai_chat_path(mode: "pantry", tab: "inventory")
      expect(response.body).to include(I18n.t("ai_chat_sessions.pantry.pending_banner"))

      post apply_pantry_ai_chat_session_path(pantry_session), params: { change_ids: [ "chg-0" ] }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry", tab: "chat"))
      expect(chicken.reload.stock_status).to eq("in_stock")
      expect(chicken.stock_quantity).to eq("1 kg")
      expect(pantry_session.reload.pending_pantry_changes).to eq([])

      pantry_session.update!(pending_pantry_changes: [ { "change_id" => "chg-0", "name" => "Pollo", "stock_status" => "low" } ])
      delete discard_pantry_ai_chat_session_path(pantry_session)
      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(pantry_session.reload.pending_pantry_changes).to eq([])
    end

    it "rejects oversized or invalid audio uploads in pantry mode with 422 without calling Gemini" do
      pantry_session = AiChatSession.create!(title: "Despensa", mode: "pantry")
      expect(GeminiClient).not_to receive(:new)

      bad_file = Rack::Test::UploadedFile.new(StringIO.new("not-audio"), "application/pdf", false, original_filename: "doc.pdf")
      post ai_chat_session_ai_chat_messages_path(pantry_session),
           params: { audio: bad_file },
           headers: { "ACCEPT" => "application/json" }

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "blocks cross-mode mutations and shows alert when apply_pantry matches 0 changes" do
      menu_session = AiChatSession.create!(title: "Menú", mode: "menu")
      pantry_session = AiChatSession.create!(
        title: "Despensa",
        mode: "pantry",
        pending_pantry_changes: [
          { "change_id" => "chg-0", "ingredient_id" => chicken.id, "name" => "Pechuga de pollo", "stock_status" => "in_stock" }
        ]
      )

      post apply_pantry_ai_chat_session_path(menu_session), params: { change_ids: [ "chg-0" ] }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.controller.invalid_mode"))

      delete discard_pantry_ai_chat_session_path(menu_session)
      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.controller.invalid_mode"))

      post generate_menu_ai_chat_session_path(pantry_session)
      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.controller.invalid_mode"))

      post apply_pantry_ai_chat_session_path(pantry_session), params: { change_ids: [ "chg-nonexistent" ] }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry", tab: "chat"))
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.pantry.none_selected_alert"))
      expect(flash[:notice]).to be_nil
    end
  end

  describe "Conversation rules strip & DELETE /ai_chat_sessions/:id/remove_rule (FEAT-28)" do
    let!(:rules_session) do
      AiChatSession.create!(
        title: "Plan con reglas",
        mode: "menu",
        week_start_date: Date.new(2026, 12, 14),
        conversation_rules: [
          {
            "id" => "rule-exc-2026-12-17-all_day",
            "kind" => "day_exception",
            "date" => "2026-12-17",
            "date_label" => "Jueves 17 dic",
            "slot" => "all_day",
            "exception_kind" => "eating_out",
            "label" => "Fuera de casa",
            "text" => "El jueves comemos fuera"
          },
          {
            "id" => "rule-wk-sin-cerdo",
            "kind" => "week_constraint",
            "label" => "Sin cerdo",
            "text" => "Esta semana sin cerdo"
          }
        ]
      )
    end

    it "renders persisted rule chips above the composer without nested forms and supports 1-click removal" do
      AiChatProposal.create!(
        ai_chat_session: rules_session,
        status: "active",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-17-lunch",
            "date" => "2026-12-17",
            "day" => "Thursday",
            "date_label" => "Jueves 17 dic",
            "slot" => "lunch",
            "entry_type" => "exception",
            "exception_kind" => "eating_out",
            "exception_label" => "Fuera de casa",
            "dish_id" => nil,
            "dish_name" => "Fuera de casa"
          }
        ],
        proposed_dishes: []
      )

      patch switch_ai_chat_session_path(rules_session)
      get ai_chat_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.css("form form")).to be_empty

      strip = doc.at_css("#copilot-rules-strip")
      expect(strip).to be_present
      expect(strip.text).to include("Jue 17 · Fuera de casa")
      expect(strip.text).to include("Sin cerdo")
      expect(doc.at_css(".living-proposal-row.is-exception")).to be_present
      expect(doc.at_css(".living-proposal-exception-badge").text).to include(I18n.t("ai_chat_sessions.proposals.exception_badge"))

      delete remove_rule_ai_chat_session_path(rules_session), params: { rule_id: "rule-wk-sin-cerdo" }
      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:notice]).to eq(I18n.t("ai_chat_sessions.rules.removed_notice"))
      expect(rules_session.reload.conversation_rules.map { |r| r["id"] }).to eq([ "rule-exc-2026-12-17-all_day" ])
    end

    it "blocks remove_rule for pantry-mode sessions" do
      pantry_session = AiChatSession.create!(title: "Despensa", mode: "pantry")

      delete remove_rule_ai_chat_session_path(pantry_session), params: { rule_id: "rule-wk-sin-cerdo" }
      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.controller.invalid_mode"))
    end

    it "redirects unauthenticated guests from remove_rule without mutating the database", :unauthenticated do
      delete remove_rule_ai_chat_session_path(rules_session), params: { rule_id: "rule-wk-sin-cerdo" }
      expect(response).to redirect_to(new_session_path)
      expect(rules_session.reload.conversation_rules.size).to eq(2)
    end
  end

  describe "Conversational Chat UI (FEAT-29 — Variant 1)" do
    let!(:chat_session) do
      AiChatSession.create!(
        title: "Conversación natural",
        mode: "menu",
        phase: "proposed",
        ready_to_generate: true,
        week_start_date: Date.new(2026, 12, 14),
        shortlist: [ { "dish_id" => dish1.id, "name" => dish1.name } ],
        proposed_plan: [ { "day" => "Monday", "lunch_dish_id" => dish1.id } ],
        proposed_dishes: [
          {
            "name" => "Sopa de plátano",
            "categories" => [ "Dinner" ],
            "ingredients" => [
              { "name" => "Plátano", "supermarket_section" => "Verdulería", "suggested_quantity" => "2 unidades" }
            ]
          }
        ],
        conversation_rules: [
          {
            "id" => "rule-wk-sin-cerdo",
            "kind" => "week_constraint",
            "label" => "Sin cerdo",
            "text" => "Esta semana sin cerdo"
          }
        ]
      )
    end

    it "embeds the living proposal card inside the assistant bubble below text, shows sticky jump bar, and omits legacy FEAT-14 controls" do
      older_msg = chat_session.ai_chat_messages.create!(role: "assistant", content: "Primera propuesta ya aplicada.")
      AiChatProposal.create!(
        ai_chat_session: chat_session,
        ai_chat_message: older_msg,
        status: "applied",
        applied_at: 10.minutes.ago,
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-14-lunch",
            "date" => "2026-12-14",
            "day" => "Monday",
            "date_label" => "Lunes 14 dic",
            "slot" => "lunch",
            "dish_id" => dish1.id,
            "dish_name" => dish1.name
          }
        ]
      )

      latest_msg = chat_session.ai_chat_messages.create!(role: "assistant", content: "Te propongo Ensalada César para la cena del Martes 15 dic.")
      active_proposal = AiChatProposal.create!(
        ai_chat_session: chat_session,
        ai_chat_message: latest_msg,
        status: "active",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => dish2.id,
            "dish_name" => dish2.name
          }
        ]
      )

      patch switch_ai_chat_session_path(chat_session)
      get ai_chat_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.css("form form")).to be_empty

      # Legacy FEAT-14 controls must never render even with legacy columns populated
      expect(doc.at_css(".copilot-phase-bar")).to be_nil
      expect(doc.at_css(".copilot-params-disclosure")).to be_nil
      expect(doc.at_css("#copilot-generate-btn")).to be_nil
      expect(doc.at_css(".copilot-back-discussion-bar")).to be_nil
      expect(doc.at_css(".copilot-shortlist-box")).to be_nil
      expect(doc.at_css(".proposed-menu-preview")).to be_nil
      expect(doc.at_css(".proposed-new-dishes-box")).to be_nil

      # Active living proposal card is embedded INSIDE the assistant bubble, below .chat-bubble-text
      assistant_bubbles = doc.css(".chat-bubble-assistant")
      expect(assistant_bubbles.size).to eq(2)

      first_bubble = assistant_bubbles.first
      expect(first_bubble.at_css(".living-proposal-card")).to be_nil
      expect(first_bubble.at_css(".living-proposal-history-pill.is-applied")).to be_present

      second_bubble = assistant_bubbles.last
      expect(second_bubble["class"]).to include("has-embedded-card")
      bubble_html = second_bubble.to_html
      expect(bubble_html.index("chat-bubble-text")).to be < bubble_html.index("living-proposal-card-#{active_proposal.id}")
      expect(doc.css(".living-proposal-card").size).to eq(1)

      # Sticky jump bar is present for active proposal
      jump_bar = doc.at_css("#copilot-pending-jump-bar")
      expect(jump_bar).to be_present
      expect(jump_bar["data-target-card-id"]).to eq("living-proposal-card-#{active_proposal.id}")
      expect(jump_bar.text).to include(I18n.t("ai_chat_sessions.pending_bar.label", count: 1))
      expect(jump_bar.text).to include(I18n.t("ai_chat_sessions.pending_bar.view_button"))

      # Simplified header with Más menu containing Historial, Dieta, and Agente
      more_menu = doc.at_css("#copilot-more-menu")
      expect(more_menu).to be_present
      expect(more_menu.at_css("#copilot-history-open-btn")).to be_present
      expect(more_menu.at_css("a[href='#{settings_path(tab: 'diet')}']")).to be_present
      expect(more_menu.at_css("a[href*='#{agent_runs_path}']")).to be_present

      # Rules strip sits above the composer form
      dock_html = doc.at_css(".copilot-bottom-dock").to_html
      expect(dock_html.index("copilot-rules-strip")).to be < dock_html.index("copilot-chat-form")
    end

    it "renders quick replies inside the last assistant bubble as real POST forms and omits them on earlier messages" do
      chat_session.ai_chat_messages.create!(
        role: "assistant",
        content: "Pregunta anterior",
        quick_replies: [ "Opción vieja" ]
      )
      chat_session.ai_chat_messages.create!(role: "user", content: "Respuesta")
      chat_session.ai_chat_messages.create!(
        role: "assistant",
        content: "Para el Martes 15 dic, ¿almuerzo o cena?",
        needs_clarification: true,
        quick_replies: [ "Almuerzo", "Cena" ]
      )

      patch switch_ai_chat_session_path(chat_session)
      get ai_chat_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.css("form form")).to be_empty
      expect(doc.at_css("#copilot-pending-jump-bar")).to be_nil

      strips = doc.css(".copilot-quick-replies-strip")
      expect(strips.size).to eq(1)

      last_assistant_bubble = doc.css(".chat-bubble-assistant").last
      expect(last_assistant_bubble.at_css(".copilot-quick-replies-strip")).to be_present
      expect(last_assistant_bubble.to_html.index("chat-bubble-text")).to be < last_assistant_bubble.to_html.index("copilot-quick-replies-strip")
      expect(response.body).not_to include("Opción vieja")

      reply_forms = last_assistant_bubble.css(".copilot-quick-replies-strip form")
      expect(reply_forms.size).to eq(2)
      expect(reply_forms.map { |f| f["action"] }).to all(eq(ai_chat_session_ai_chat_messages_path(chat_session)))
      expect(reply_forms.map { |f| f.at_css('input[name="ai_chat_message[content]"]')["value"] }).to eq([ "Almuerzo", "Cena" ])
    end

    it "redirects unauthenticated guests from GET /ai_chat without creating a session", :unauthenticated do
      expect {
        get ai_chat_path
      }.not_to change(AiChatSession, :count)
      expect(response).to redirect_to(new_session_path)
    end
  end
end
