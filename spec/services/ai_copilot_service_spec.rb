require "rails_helper"

RSpec.describe AiCopilotService do
  include ActiveSupport::Testing::TimeHelpers

  let!(:dish1) { Dish.create!(name: "Carne molida con papas", category: "Lunch") }
  let!(:dish2) { Dish.create!(name: "Pasta boloñesa", category: "Dinner") }
  let(:service) { described_class.new }

  describe "#export_catalog" do
    it "exports all dishes and includes user restrictions" do
      result = service.export_catalog("Plan Monday to Friday. No chicken.")

      expect(result[:restrictions]).to eq("Plan Monday to Friday. No chicken.")
      expect(result[:dish_catalog]).to be_an(Array)
      expect(result[:dish_catalog].size).to eq(2)
      expect(result[:dish_catalog]).to include(
        { id: dish1.id, name: "Carne molida con papas", category: "Lunch", categories: [ "Lunch" ] },
        { id: dish2.id, name: "Pasta boloñesa", category: "Dinner", categories: [ "Dinner" ] }
      )
    end
  end

  describe "#import_plan" do
    it "imports a valid JSON payload and updates MealPlan records" do
      payload = {
        status: "success",
        meal_plan: [
          { day: "Monday", lunch_dish_id: dish1.id, dinner_dish_id: dish2.id },
          { day: "Tuesday", lunch_dish_id: dish2.id, dinner_dish_id: nil }
        ]
      }.to_json

      expect(service.import_plan(payload)).to be true

      monday_plan = MealPlan.find_by!(date: PlanningWeek.current.date_for_weekday("Monday"))
      expect(monday_plan.lunch_dish).to eq(dish1)
      expect(monday_plan.dinner_dish).to eq(dish2)

      tuesday_plan = MealPlan.find_by!(date: PlanningWeek.current.date_for_weekday("Tuesday"))
      expect(tuesday_plan.lunch_dish).to eq(dish2)
      expect(tuesday_plan.dinner_dish).to be_nil
    end

    it "returns false and rolls back if payload is invalid JSON" do
      expect(service.import_plan("invalid json")).to be false
      expect(MealPlan.count).to eq(0)
    end
  end

  describe "#converse! (FEAT-26 intent-driven 2-week horizon)" do
    let(:chat_session) { AiChatSession.create!(title: "Planificación Semanal") }
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it "handles ask_today with 2-3 quick replies without creating or overwriting an active proposal" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        existing_change = {
          "change_id" => "chg-2026-12-16-dinner",
          "date" => "2026-12-16",
          "day" => "Wednesday",
          "date_label" => "Miércoles 16 dic",
          "slot" => "dinner",
          "dish_id" => dish2.id,
          "dish_name" => dish2.name,
          "new_dish_name" => nil
        }
        chat_session.update!(phase: "proposed", proposed_changes: [ existing_change ])

        captured_instruction = nil
        allow(gemini_client).to receive(:generate_intent_response) do |args|
          captured_instruction = args[:system_instruction]
          {
            intent: "ask_today",
            reply: "Para hoy (Lunes 14 dic) te sugiero Carne molida con papas o Pasta boloñesa.",
            needs_clarification: false,
            quick_replies: [ "Carne molida con papas", "Pasta boloñesa" ],
            proposed_changes: [ { "date" => "2026-12-14", "slot" => "lunch", "dish_id" => dish1.id } ],
            new_dishes: [],
            rules: []
          }
        end

        msg = service_with_client.converse!(session: chat_session, user_message: "¿Qué cocino hoy?")

        expect(captured_instruction).to include("HORIZON_CALENDAR")
        expect(captured_instruction).to include("NEAREST_UPCOMING_WEEKDAYS")
        expect(captured_instruction).to include("TODAY_SCHEDULE")
        expect(msg.intent).to eq("ask_today")
        expect(msg.quick_replies).to eq([ "Carne molida con papas", "Pasta boloñesa" ])
        expect(msg.proposed_changes).to eq([])

        chat_session.reload
        expect(chat_session.proposed_changes).to eq([ existing_change ])
      end
    end

    it "handles plan_slot with missing slot by asking clarification with exact date and zero proposed_changes" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        allow(gemini_client).to receive(:generate_intent_response).and_return({
          intent: "plan_slot",
          reply: "Para el Martes 15 dic, ¿quieres las hamburguesas para almuerzo o cena?",
          needs_clarification: true,
          quick_replies: [ "Almuerzo", "Cena" ],
          proposed_changes: [ { "date" => "2026-12-15", "slot" => "dinner", "dish_id" => dish1.id } ],
          new_dishes: [],
          rules: []
        })

        msg = service_with_client.converse!(session: chat_session, user_message: "Hamburguesas el próximo martes")

        expect(msg.intent).to eq("plan_slot")
        expect(msg.needs_clarification?).to be true
        expect(msg.quick_replies).to eq([ "Almuerzo", "Cena" ])
        expect(msg.content).to include("Martes 15 dic")
        expect(msg.proposed_changes).to eq([])
        expect(chat_session.reload.proposed_changes).to eq([])
      end
    end

    it "handles plan_slot with date+slot, generates stable chg-YYYY-MM-DD-slot ID, guarantees exact date echo, and applies selectively" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        MealPlan.create!(date: Date.new(2026, 12, 15), lunch_dish: dish1, dinner_dish: nil)
        MealPlan.create!(date: Date.new(2026, 12, 16), lunch_dish: dish2, dinner_dish: dish1)

        allow(gemini_client).to receive(:generate_intent_response).and_return({
          intent: "plan_slot",
          reply: "Listo, propongo Hamburguesas caseras para esa cena.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "dinner", "dish_id" => nil, "new_dish_name" => "Hamburguesas caseras" }
          ],
          new_dishes: [
            {
              "name" => "Hamburguesas caseras",
              "categories" => [ "Dinner" ],
              "ingredients" => [
                { "name" => "Carne molida", "supermarket_section" => "Carnicería", "suggested_quantity" => "150g" }
              ]
            }
          ],
          rules: [ { "scope" => "temporary", "text" => "Noche de hamburguesas" } ]
        })

        msg = service_with_client.converse!(session: chat_session, user_message: "Cena el próximo martes: hamburguesas caseras")

        expect(msg.intent).to eq("plan_slot")
        expect(msg.content).to include("Martes 15 dic")
        expect(msg.rules).to eq([ { "scope" => "temporary", "text" => "Noche de hamburguesas" } ])
        expect(msg.proposed_changes.size).to eq(1)
        expect(msg.proposed_changes.first).to include(
          "change_id" => "chg-2026-12-15-dinner",
          "date" => "2026-12-15",
          "day" => "Tuesday",
          "date_label" => "Martes 15 dic",
          "slot" => "dinner",
          "new_dish_name" => "Hamburguesas caseras"
        )

        chat_session.reload
        expect(chat_session.proposed?).to be true
        expect(chat_session.proposed_changes.size).to eq(1)
        expect(chat_session.proposed_dishes.size).to eq(1)

        expect(service_with_client.apply_session_plan!(chat_session)).to be true

        tuesday = MealPlan.find_by!(date: Date.new(2026, 12, 15))
        expect(tuesday.lunch_dish).to eq(dish1)
        expect(tuesday.dinner_dish.name).to eq("Hamburguesas caseras")

        wednesday = MealPlan.find_by!(date: Date.new(2026, 12, 16))
        expect(wednesday.lunch_dish).to eq(dish2)
        expect(wednesday.dinner_dish).to eq(dish1)
      end
    end

    it "handles adjust_partial targeting only specified dates/slots across current and next week without touching other days" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        MealPlan.create!(date: Date.new(2026, 12, 14), lunch_dish: dish1, dinner_dish: dish2)

        allow(gemini_client).to receive(:generate_intent_response).and_return({
          intent: "adjust_partial",
          reply: "Ajusté el almuerzo del Miércoles 16 dic y la cena del Lunes 21 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-16", "slot" => "lunch", "dish_id" => dish1.id },
            { "date" => "2026-12-21", "slot" => "dinner", "dish_id" => dish2.id }
          ],
          new_dishes: [],
          rules: []
        })

        msg = service_with_client.converse!(session: chat_session, user_message: "Pon carne el miércoles al mediodía y pasta el lunes próximo en la noche")

        expect(msg.intent).to eq("adjust_partial")
        expect(msg.proposed_changes.map { |c| c["change_id"] }).to eq([
          "chg-2026-12-16-lunch",
          "chg-2026-12-21-dinner"
        ])

        expect(service_with_client.apply_session_plan!(chat_session.reload)).to be true

        expect(MealPlan.find_by!(date: Date.new(2026, 12, 14)).lunch_dish).to eq(dish1)
        expect(MealPlan.find_by!(date: Date.new(2026, 12, 16)).lunch_dish).to eq(dish1)
        expect(MealPlan.find_by!(date: Date.new(2026, 12, 16)).dinner_dish).to be_nil
        expect(MealPlan.find_by!(date: Date.new(2026, 12, 21)).dinner_dish).to eq(dish2)
        expect(MealPlan.find_by!(date: Date.new(2026, 12, 21)).lunch_dish).to be_nil
      end
    end

    it "handles clarify_ambiguous by setting needs_clarification and defaulting scope quick replies" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        allow(gemini_client).to receive(:generate_intent_response).and_return({
          intent: "clarify_ambiguous",
          reply: "¿Para qué período quieres que armemos el menú?",
          needs_clarification: true,
          quick_replies: [],
          proposed_changes: [],
          new_dishes: [],
          rules: []
        })

        msg = service_with_client.converse!(session: chat_session, user_message: "Haz el menú")

        expect(msg.intent).to eq("clarify_ambiguous")
        expect(msg.needs_clarification?).to be true
        expect(msg.proposed_changes).to eq([])
        expect(msg.quick_replies).to eq([
          "Solo hoy",
          "Mañana",
          "Lo que queda de semana",
          "Semana completa"
        ])
      end
    end

    it "politely declines dates beyond the 2-week horizon even if Gemini returns out-of-horizon changes" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        # Horizon is 2026-12-14..2026-12-27; 2026-12-29 is beyond horizon
        allow(gemini_client).to receive(:generate_intent_response).and_return({
          intent: "plan_slot",
          reply: "Te pongo Pasta boloñesa el Martes 29 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-29", "slot" => "dinner", "dish_id" => dish2.id }
          ],
          new_dishes: [],
          rules: []
        })

        msg = service_with_client.converse!(session: chat_session, user_message: "Pasta el 29 de diciembre")

        expect(msg.intent).to eq("decline_out_of_horizon")
        expect(msg.proposed_changes).to eq([])
        expect(msg.proposed_dishes).to eq([])
        expect(msg.quick_replies).to eq([])
        expect(msg.content).to include("Domingo 27 dic")
        expect(chat_session.reload.proposed_changes).to eq([])
        expect(chat_session.proposed_dishes).to eq([])
        expect(chat_session.discussing?).to be true
      end
    end

    it "does not persist hallucinated new_dishes on clarification or out-of-horizon turns" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        allow(gemini_client).to receive(:generate_intent_response).and_return({
          intent: "plan_slot",
          reply: "Para el Martes 15 dic, ¿almuerzo o cena?",
          needs_clarification: true,
          quick_replies: [ "Almuerzo", "Cena" ],
          proposed_changes: [],
          new_dishes: [
            { "name" => "Hamburguesas caseras", "categories" => [ "Dinner" ], "ingredients" => [] }
          ],
          rules: []
        })

        msg = service_with_client.converse!(session: chat_session, user_message: "Hamburguesas el próximo martes")

        expect(msg.proposed_dishes).to eq([])
        expect(chat_session.reload.proposed_dishes).to eq([])
      end
    end

    it "appends a localized notice when a response mixes valid in-horizon dates with out-of-horizon dates and resolves existing dish names" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        allow(gemini_client).to receive(:generate_intent_response).and_return({
          intent: "adjust_partial",
          reply: "Propongo Pasta boloñesa el Miércoles 16 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-16", "slot" => "dinner", "dish_id" => nil, "new_dish_name" => "pasta boloñesa" },
            { "date" => "2027-01-05", "slot" => "lunch", "dish_id" => dish1.id }
          ],
          new_dishes: [],
          rules: []
        })

        msg = service_with_client.converse!(session: chat_session, user_message: "Pasta el miércoles y carne el 5 de enero")

        expect(msg.intent).to eq("adjust_partial")
        expect(msg.proposed_changes.size).to eq(1)
        expect(msg.proposed_changes.first).to include("dish_id" => dish2.id, "new_dish_name" => nil)
        expect(msg.content).to include("Miércoles 16 dic")
        expect(msg.content).to include(I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice", max_date: "Domingo 27 dic"))
      end
    end

    it "does not persist an orphaned user message when GeminiClient raises ApiError" do
      allow(gemini_client).to receive(:generate_intent_response).and_raise(GeminiClient::ApiError.new("HTTP 500"))

      expect {
        service_with_client.converse!(
          session: chat_session,
          user_message: "Mensaje fallido"
        )
      }.to raise_error(GeminiClient::ApiError)

      expect(chat_session.ai_chat_messages.count).to eq(0)
    end
  end

  describe "#generate_menu! (transitional bridge)" do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it "generates a full-week proposal using INTENT_CHAT_SCHEMA and populates proposed_changes and proposed_plan" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 7, 10, 0, 0) do
        chat_session = AiChatSession.create!(
          title: "Plan semanal",
          week_start_date: Date.new(2026, 12, 7),
          shortlist: [ { "dish_id" => dish1.id, "name" => dish1.name } ],
          ready_to_generate: true
        )
        chat_session.ai_chat_messages.create!(role: "user", content: "Quiero carne molida esta semana")

        captured_instruction = nil
        allow(gemini_client).to receive(:generate_intent_response) do |args|
          captured_instruction = args[:system_instruction]
          {
            intent: "plan_full_week",
            reply: "¡Menú semanal listo para Lunes 7 dic y Martes 8 dic!",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-07", "slot" => "lunch", "dish_id" => dish1.id },
              { "date" => "2026-12-07", "slot" => "dinner", "dish_id" => 999_999 },
              { "date" => "2026-12-08", "slot" => "lunch", "dish_id" => dish2.id },
              { "date" => "2026-12-08", "slot" => "dinner", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: []
          }
        end

        msg = service_with_client.generate_menu!(session: chat_session)

        expect(msg.role).to eq("assistant")
        expect(captured_instruction).to include("RECENT_WEEKS")
        expect(captured_instruction).to include("HORIZON_CALENDAR")

        chat_session.reload
        expect(chat_session.proposed?).to be true
        expect(chat_session.ready_to_generate?).to be false
        expect(chat_session.proposed_changes.size).to eq(3)
        expect(chat_session.proposed_plan).to eq([
          { "day" => "Monday", "lunch_dish_id" => dish1.id, "dinner_dish_id" => nil },
          { "day" => "Tuesday", "lunch_dish_id" => dish2.id, "dinner_dish_id" => dish1.id }
        ])
      end
    end

    it "keeps session in discussing phase when generate_menu! produces no valid in-horizon changes" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        stale_session = AiChatSession.create!(
          title: "Sesión antigua",
          phase: "discussing",
          week_start_date: Date.new(2026, 10, 5)
        )

        captured_messages = nil
        allow(gemini_client).to receive(:generate_intent_response) do |args|
          captured_messages = args[:messages]
          {
            intent: "plan_full_week",
            reply: "¿Quieres incluir el fin de semana?",
            needs_clarification: true,
            quick_replies: [ "Solo lunes a viernes", "Toda la semana" ],
            proposed_changes: [],
            new_dishes: [],
            rules: []
          }
        end

        service_with_client.generate_menu!(session: stale_session)

        expect(captured_messages.last[:content]).to include("2026-W51")
        expect(stale_session.reload.discussing?).to be true
        expect(stale_session.proposed_changes).to eq([])
      end
    end
  end

  describe "#remove_shortlist_item! and #back_to_discussion!" do
    it "removes a shortlisted item case-insensitively and persists" do
      chat_session = AiChatSession.create!(
        title: "Shortlist",
        shortlist: [
          { "dish_id" => dish1.id, "name" => "Carne molida con papas" },
          { "dish_id" => nil, "name" => "Tacos de pescado" }
        ]
      )

      service.remove_shortlist_item!(chat_session, name: "tacos de pescado")

      expect(chat_session.reload.shortlist).to eq([
        { "dish_id" => dish1.id, "name" => "Carne molida con papas" }
      ])
    end

    it "transitions from proposed back to discussing while clearing proposed_changes and proposed_plan" do
      chat_session = AiChatSession.create!(
        title: "Volver a conversar",
        phase: "proposed",
        shortlist: [ { "dish_id" => dish1.id, "name" => dish1.name } ],
        proposed_dishes: [ { "name" => "Tacos", "categories" => [ "Dinner" ], "ingredients" => [] } ],
        proposed_plan: [ { "day" => "Monday", "lunch_dish_id" => dish1.id } ],
        proposed_changes: [ { "change_id" => "chg-2026-12-14-lunch", "date" => "2026-12-14", "slot" => "lunch", "dish_id" => dish1.id } ]
      )

      service.back_to_discussion!(chat_session)

      chat_session.reload
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.proposed_changes).to eq([])
      expect(chat_session.shortlist.size).to eq(1)
      expect(chat_session.proposed_dishes.size).to eq(1)
    end
  end

  describe "#apply_session_plan!" do
    it "applies a proposed session plan to MealPlan and resets phase, shortlist, and status" do
      chat_session = AiChatSession.create!(
        title: "Plan Semanal",
        phase: "proposed",
        week_start_date: PlanningWeek.current.start_date,
        shortlist: [ { "dish_id" => dish1.id, "name" => dish1.name } ],
        ready_to_generate: true,
        proposed_plan: [
          { "day" => "Wednesday", "lunch_dish_id" => dish1.id, "dinner_dish_id" => dish2.id }
        ]
      )

      expect(service.apply_session_plan!(chat_session)).to be true
      chat_session.reload
      expect(chat_session.applied?).to be true
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.proposed_changes).to eq([])
      expect(chat_session.shortlist).to eq([])
      expect(chat_session.ready_to_generate?).to be false

      wednesday = MealPlan.find_by!(date: chat_session.target_week.date_for_weekday("Wednesday"))
      expect(wednesday.lunch_dish).to eq(dish1)
      expect(wednesday.dinner_dish).to eq(dish2)
    end

    it "applies user plan_overrides including catalog IDs, new:<name>, and blank (untouched) slots" do
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday("Thursday"), lunch_dish: dish1, dinner_dish: dish2)

      chat_session = AiChatSession.create!(
        title: "Plan con Overrides",
        phase: "proposed",
        week_start_date: PlanningWeek.current.start_date,
        proposed_dishes: [
          {
            "name" => "Pollo al curry",
            "categories" => [ "Lunch", "Dinner" ],
            "ingredients" => [
              { "name" => "Pechuga de pollo", "supermarket_section" => "Carnicería", "suggested_quantity" => "150g" }
            ]
          }
        ],
        proposed_plan: [
          { "day" => "Thursday", "lunch_dish_id" => dish2.id, "dinner_dish_id" => dish1.id }
        ]
      )

      plan_overrides = {
        "Thursday" => {
          "lunch_dish_id" => "",
          "dinner_dish_id" => "new:Pollo al curry"
        }
      }

      expect(service.apply_session_plan!(chat_session, plan_overrides: plan_overrides)).to be true

      new_dish = Dish.find_by!(name: "Pollo al curry")
      thursday = MealPlan.find_by!(date: chat_session.target_week.date_for_weekday("Thursday"))
      expect(thursday.lunch_dish).to eq(dish1)
      expect(thursday.dinner_dish).to eq(new_dish)
    end

    it "in discussing phase persists proposed_dishes only, clears proposed_dishes, stays in discussing, and does not touch MealPlan" do
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday("Monday"), lunch_dish: dish1, dinner_dish: dish2)
      chat_session = AiChatSession.create!(
        title: "Solo platos en discusión",
        phase: "discussing",
        shortlist: [ { "dish_id" => nil, "name" => "Pescado al vapor" } ],
        proposed_dishes: [
          {
            "name" => "Pescado al vapor",
            "categories" => [ "Lunch", "Dinner" ],
            "ingredients" => [
              { "name" => "Pescado", "supermarket_section" => "Carnicería", "suggested_quantity" => "300g" }
            ]
          }
        ]
      )

      expect(service.apply_session_plan!(chat_session)).to be true
      expect(Dish.find_by!(name: "Pescado al vapor").categories).to eq([ "Lunch", "Dinner" ])

      chat_session.reload
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_dishes).to eq([])
      expect(chat_session.shortlist.size).to eq(1)

      monday = MealPlan.find_by!(date: PlanningWeek.current.date_for_weekday("Monday"))
      expect(monday.lunch_dish).to eq(dish1)
      expect(monday.dinner_dish).to eq(dish2)
    end

    it "applies cross-week proposed_changes alongside target_week plan_overrides and skips deleted dish IDs safely" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        chat_session = AiChatSession.create!(
          title: "Ajuste multi-semana",
          phase: "proposed",
          week_start_date: Date.new(2026, 12, 14),
          proposed_plan: [
            { "day" => "Wednesday", "lunch_dish_id" => dish1.id, "dinner_dish_id" => nil }
          ],
          proposed_changes: [
            { "change_id" => "chg-2026-12-16-lunch", "date" => "2026-12-16", "slot" => "lunch", "dish_id" => dish1.id },
            { "change_id" => "chg-2026-12-21-dinner", "date" => "2026-12-21", "slot" => "dinner", "dish_id" => dish2.id },
            { "change_id" => "chg-2026-12-22-lunch", "date" => "2026-12-22", "slot" => "lunch", "dish_id" => 999_999 }
          ]
        )

        result = service.apply_session_plan!(
          chat_session,
          plan_overrides: { "Wednesday" => { "lunch_dish_id" => dish1.id.to_s, "dinner_dish_id" => "" } }
        )

        expect(result).to be true
        expect(MealPlan.find_by!(date: Date.new(2026, 12, 16)).lunch_dish).to eq(dish1)
        expect(MealPlan.find_by!(date: Date.new(2026, 12, 21)).dinner_dish).to eq(dish2)
        expect(MealPlan.find_by(date: Date.new(2026, 12, 22))).to be_nil
      end
    end
  end

  describe "#suggest_ingredients_for_dish" do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it "returns normalized category and ingredients with existing ingredient IDs matched" do
      existing = Ingredient.create!(name: "Carne molida", supermarket_section: "Carnicería")
      allow(gemini_client).to receive(:suggest_dish_ingredients).and_return({
        category: "Dinner",
        ingredients: [
          { "name" => "carne molida", "supermarket_section" => "Carnicería", "suggested_quantity" => "400g" },
          { "name" => "Tortillas de maíz", "supermarket_section" => "Panadería", "suggested_quantity" => "1 paquete" }
        ]
      })

      result = service_with_client.suggest_ingredients_for_dish("Tacos de carne")
      expect(result[:category]).to eq("Dinner")
      expect(result[:categories]).to eq([ "Dinner" ])
      expect(result[:ingredients].first[:ingredient_id]).to eq(existing.id)
      expect(result[:ingredients].first[:name]).to eq("Carne molida")
      expect(result[:ingredients].last[:ingredient_id]).to be_nil
      expect(result[:ingredients].last[:name]).to eq("Tortillas de maíz")
    end
  end

  describe "household diet, cooked history, and pantry context injection" do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it "injects HouseholdSetting diet_guidelines, RECENT_WEEKS cooked status, PANTRY_INVENTORY, and AD_HOC_PANTRY_AND_LEFTOVERS" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 9, 10, 0, 0) do
        HouseholdSetting.current.update!(
          servings_multiplier: 2,
          diet_guidelines: "Pareja joven en Venezuela. Priorizar meal prep en 2 tandas."
        )
        MealPlan.create!(
          date: Date.new(2026, 12, 1),
          lunch_dish: dish1,
          lunch_cooked: false,
          dinner_dish: dish2,
          dinner_cooked: true
        )
        Ingredient.create!(
          name: "Pechuga de pollo",
          supermarket_section: "Carnicería",
          pantry_staple: false,
          stock_status: "in_stock",
          stock_quantity: "1 kg",
          stock_updated_at: 1.day.ago
        )
        PantryItem.create!(
          name: "Sobras de pasta",
          stock_status: "in_stock",
          stock_quantity: "2 porciones",
          notes: "Hecha ayer",
          stock_updated_at: 1.day.ago
        )

        chat_session = AiChatSession.create!(title: "Plan contexto completo")
        captured_instruction = nil
        allow(gemini_client).to receive(:generate_intent_response) do |args|
          captured_instruction = args[:system_instruction]
          {
            intent: "ask_today",
            reply: "Puedes aprovechar las sobras de pasta hoy (Miércoles 9 dic).",
            needs_clarification: false,
            quick_replies: [ "Sobras de pasta" ],
            proposed_changes: [],
            new_dishes: [],
            rules: []
          }
        end

        service_with_client.converse!(session: chat_session, user_message: "¿Qué cocino hoy?")

        expect(captured_instruction).to include("Pareja joven en Venezuela. Priorizar meal prep en 2 tandas.")
        expect(captured_instruction).to include("Household size: 2")
        expect(captured_instruction).to include("CURRENT_DATE_CARACAS: 2026-12-09")
        expect(captured_instruction).to include("PANTRY_INVENTORY")
        expect(captured_instruction).to include("Pechuga de pollo")
        expect(captured_instruction).to include("AD_HOC_PANTRY_AND_LEFTOVERS")
        expect(captured_instruction).to include("Sobras de pasta")
        expect(captured_instruction).to include('"lunch_cooked":false')
        expect(captured_instruction).to include('"dinner_cooked":true')
      end
    end

    it "persists detected day_exception and week_constraint rules, injects ACTIVE_CONVERSATION_RULES on later turns, and handles chat-driven removal" do
      travel_to Date.new(2026, 12, 14) do
        chat_session = AiChatSession.create!(title: "Excepciones")
        captured_instructions = []

        allow(gemini_client).to receive(:generate_intent_response) do |args|
          captured_instructions << args[:system_instruction]
          if captured_instructions.size == 1
            {
              intent: "adjust_partial",
              proposal_action: "refine_in_place",
              reply: "Anotado: el Jueves 17 dic comen fuera y esta semana sin cerdo.",
              needs_clarification: false,
              quick_replies: [],
              proposed_changes: [
                {
                  "date" => "2026-12-17",
                  "slot" => "lunch",
                  "entry_type" => "exception",
                  "exception_kind" => "eating_out",
                  "exception_label" => "Fuera de casa"
                },
                {
                  "date" => "2026-12-17",
                  "slot" => "dinner",
                  "entry_type" => "exception",
                  "exception_kind" => "eating_out",
                  "exception_label" => "Fuera de casa"
                }
              ],
              new_dishes: [],
              rules: [
                {
                  "action" => "add",
                  "kind" => "day_exception",
                  "date" => "2026-12-17",
                  "slot" => "all_day",
                  "exception_kind" => "eating_out",
                  "label" => "Fuera de casa",
                  "text" => "El jueves comemos fuera"
                },
                {
                  "action" => "add",
                  "kind" => "week_constraint",
                  "label" => "Sin cerdo",
                  "text" => "Esta semana sin cerdo"
                }
              ]
            }
          else
            pork_rule_id = chat_session.reload.conversation_rules.find { |r| r["kind"] == "week_constraint" }["id"]
            {
              intent: "ask_today",
              proposal_action: "keep_unchanged",
              reply: "Listo, quité la restricción de sin cerdo.",
              needs_clarification: false,
              quick_replies: [],
              proposed_changes: [],
              new_dishes: [],
              rules: [
                { "action" => "remove", "rule_id" => pork_rule_id, "text" => "Quitar sin cerdo" }
              ]
            }
          end
        end

        service_with_client.converse!(session: chat_session, user_message: "El jueves comemos fuera y esta semana sin cerdo")

        chat_session.reload
        expect(chat_session.conversation_rules.size).to eq(2)
        expect(chat_session.active_proposal).to be_present
        expect(chat_session.active_proposal.proposed_changes.size).to eq(2)
        expect(chat_session.active_proposal.proposed_changes.first["entry_type"]).to eq("exception")
        expect(chat_session.active_proposal.proposed_changes.first["exception_label"]).to eq("Fuera de casa")

        service_with_client.converse!(session: chat_session, user_message: "Quita la regla de sin cerdo")

        expect(captured_instructions.second).to include("ACTIVE_CONVERSATION_RULES (JSON):")
        expect(captured_instructions.second).to include("Sin cerdo")
        expect(captured_instructions.second).to include("Fuera de casa")

        chat_session.reload
        expect(chat_session.conversation_rules.size).to eq(1)
        expect(chat_session.conversation_rules.first["label"]).to eq("Fuera de casa")
      end
    end

    it "rejects out-of-horizon day_exception rules from both ai_chat_messages and session.conversation_rules" do
      travel_to Date.new(2026, 12, 14) do
        chat_session = AiChatSession.create!(title: "Fuera de horizonte")

        allow(gemini_client).to receive(:generate_intent_response).and_return(
          intent: "plan_slot",
          proposal_action: "keep_unchanged",
          reply: "Anotado para el 25 de enero.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [],
          new_dishes: [],
          rules: [
            {
              "action" => "add",
              "kind" => "day_exception",
              "date" => "2027-01-25",
              "slot" => "all_day",
              "exception_kind" => "eating_out",
              "label" => "Fuera de casa",
              "text" => "El 25 de enero comemos fuera"
            }
          ]
        )

        msg = service_with_client.converse!(session: chat_session, user_message: "El 25 de enero comemos fuera")

        expect(msg.intent).to eq("decline_out_of_horizon")
        expect(msg.rules).to eq([])
        expect(chat_session.reload.conversation_rules).to eq([])
      end
    end

    it "clears existing slot exceptions when applying a legacy proposed_plan over an exception slot" do
      travel_to Date.new(2026, 12, 14) do
        target_monday = Date.new(2026, 12, 14)
        plan = MealPlan.create!(
          date: target_monday,
          lunch_exception_kind: "eating_out",
          lunch_exception_label: "Fuera de casa",
          dinner_exception_kind: "delivery",
          dinner_exception_label: "Pedido · Pizza"
        )
        chat_session = AiChatSession.create!(
          title: "Legacy apply over exception",
          phase: "proposed",
          week_start_date: target_monday,
          proposed_plan: [
            { "day" => "Monday", "lunch_dish_id" => dish1.id, "dinner_dish_id" => dish2.id }
          ]
        )

        expect(service.apply_session_plan!(chat_session)).to be(true)

        plan.reload
        expect(plan.lunch_dish).to eq(dish1)
        expect(plan.lunch_exception?).to be(false)
        expect(plan.dinner_dish).to eq(dish2)
        expect(plan.dinner_exception?).to be(false)
      end
    end

    describe "FIX-08 exception-row to conversation_rules mirroring and active-exception guard" do
      it "derives a day_exception rule server-side when a mixed dish + exception message returns rules: []" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(title: "Mixto plato y excepción")
          captured_instruction = nil

          allow(gemini_client).to receive(:generate_intent_response) do |args|
            captured_instruction = args[:system_instruction]
            {
              intent: "adjust_partial",
              proposal_action: "create_new",
              reply: "Anotado: Pollo guisado el Martes 15 dic al almuerzo y el Sábado 19 dic cenan fuera.",
              needs_clarification: false,
              quick_replies: [],
              proposed_changes: [
                { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id },
                {
                  "date" => "2026-12-19",
                  "slot" => "dinner",
                  "entry_type" => "exception",
                  "exception_kind" => "eating_out",
                  "exception_label" => "Fuera de casa"
                }
              ],
              new_dishes: [],
              rules: [],
              profile_suggestions: [
                { "kind" => "allergy", "text" => "camarón" }
              ]
            }
          end

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Pon pollo a la plancha para el almuerzo de mañana, el sábado en la cena comemos fuera, y recuerda que en casa somos alérgicos al camarón"
          )

          expect(captured_instruction).to include("MANDATORY PAIRING")
          expect(msg.rules.size).to eq(1)
          expect(msg.rules.first).to include(
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-19",
            "slot" => "dinner",
            "exception_kind" => "eating_out",
            "label" => "Fuera de casa"
          )

          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.size).to eq(1)
          expect(persisted_rules.first["id"]).to eq("rule-exc-2026-12-19-dinner")
          expect(ConversationRuleManager.chip_label(persisted_rules.first)).to eq("Sáb 19 cena · Fuera de casa")
          expect(msg.profile_suggestions.first["text"]).to eq("camarón")
        end
      end

      it "derives a day_exception rule when a standalone day exception returns rules: []" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(title: "Excepción sola")

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "create_new",
            reply: "Listo, el Viernes 18 dic piden pizza para la cena.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-18",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "delivery",
                "exception_label" => "Pedido · Pizza"
              }
            ],
            new_dishes: [],
            rules: []
          )

          service_with_client.converse!(session: chat_session, user_message: "El viernes en la cena pedimos pizza")

          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.size).to eq(1)
          expect(persisted_rules.first["id"]).to eq("rule-exc-2026-12-18-dinner")
          expect(persisted_rules.first["exception_kind"]).to eq("delivery")
          expect(persisted_rules.first["label"]).to eq("Pedido · Pizza")
        end
      end

      it "does not create duplicate rules when Gemini already returns the matching day_exception rule" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(title: "Sin duplicados")

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "create_new",
            reply: "Anotado: Sábado 19 dic cenan fuera.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-19",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              }
            ],
            new_dishes: [],
            rules: [
              {
                "action" => "add",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "slot" => "dinner",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "El sábado en la cena comemos fuera"
              }
            ]
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "El sábado cenamos fuera")

          expect(msg.rules.size).to eq(1)
          expect(chat_session.reload.active_conversation_rules.size).to eq(1)
        end
      end

      it "does not duplicate or downgrade an existing all_day rule already persisted on the session" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Regla all_day existente",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-all_day",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "all_day",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado fuera de casa"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "refine_in_place",
            reply: "Mantengo el Sábado 19 dic fuera de casa.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-19",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              }
            ],
            new_dishes: [],
            rules: []
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "Revisa el sábado")

          expect(msg.rules).to eq([])
          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.size).to eq(1)
          expect(persisted_rules.first["id"]).to eq("rule-exc-2026-12-19-all_day")
        end
      end

      it "merges lunch and dinner exception rows on the same date with matching kind and label into a single all_day rule" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(title: "Día completo derivado")

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "create_new",
            reply: "Anotado: el Jueves 17 dic comen fuera todo el día.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-17",
                "slot" => "lunch",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              },
              {
                "date" => "2026-12-17",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              }
            ],
            new_dishes: [],
            rules: []
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "El jueves comemos fuera todo el día")

          expect(msg.rules.size).to eq(1)
          expect(msg.rules.first["slot"]).to eq("all_day")
          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.size).to eq(1)
          expect(persisted_rules.first["id"]).to eq("rule-exc-2026-12-17-all_day")
          expect(ConversationRuleManager.chip_label(persisted_rules.first)).to eq("Jue 17 · Fuera de casa")
        end
      end

      it "keeps separate lunch and dinner rules when the same date has different exception kinds or labels" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(title: "Dos excepciones distintas")

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "create_new",
            reply: "Listo: el Jueves 17 dic almuerzan fuera y cenan pizza pedida.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-17",
                "slot" => "lunch",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              },
              {
                "date" => "2026-12-17",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "delivery",
                "exception_label" => "Pedido · Pizza"
              }
            ],
            new_dishes: [],
            rules: []
          )

          service_with_client.converse!(session: chat_session, user_message: "El jueves almuerzo fuera y cena pizza")

          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.map { |r| r["id"] }).to contain_exactly(
            "rule-exc-2026-12-17-lunch",
            "rule-exc-2026-12-17-dinner"
          )
        end
      end

      it "does not re-derive a day_exception rule that was explicitly removed in the same turn" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Remoción en mismo turno",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-dinner",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "dinner",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado cena fuera"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "refine_in_place",
            reply: "Quité la regla del Sábado 19 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-19",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              }
            ],
            new_dishes: [],
            rules: [
              { "action" => "remove", "rule_id" => "rule-exc-2026-12-19-dinner", "text" => "Quitar excepción del sábado" }
            ]
          )

          service_with_client.converse!(session: chat_session, user_message: "Quita la excepción del sábado")

          expect(chat_session.reload.active_conversation_rules).to eq([])
        end
      end

      it "strips dishes proposed on a slot covered by an active day_exception rule on later turns, prunes orphaned new dishes, and explains how to remove the rule" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Guard de excepción activa",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-dinner",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "dinner",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado cena fuera"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "plan_full_week",
            proposal_action: "create_new",
            reply: "Aquí tienes el plan para el Sábado 19 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-19", "slot" => "lunch", "dish_id" => dish1.id },
              { "date" => "2026-12-19", "slot" => "dinner", "dish_id" => nil, "new_dish_name" => "Tacos de carne" }
            ],
            new_dishes: [
              {
                "name" => "Tacos de carne",
                "categories" => [ "Dinner" ],
                "ingredients" => [
                  { "name" => "Tortillas", "supermarket_section" => "Víveres", "suggested_quantity" => "2 unidades" }
                ]
              }
            ],
            rules: []
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "Planifica el sábado completo")

          expect(msg.proposed_changes.size).to eq(1)
          expect(msg.proposed_changes.first["slot"]).to eq("lunch")
          expect(msg.proposed_dishes).to eq([])
          expect(msg.content).to include("Sáb 19 cena · Fuera de casa")
          expect(msg.content).to include("×")
          expect(chat_session.reload.active_proposal.proposed_changes.map { |c| c["slot"] }).to eq([ "lunch" ])
        end
      end

      it "allows scheduling a dish on a previously excepted slot when the rule is removed in the same turn" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Quitar regla y poner plato",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-dinner",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "dinner",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado cena fuera"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "plan_slot",
            proposal_action: "refine_in_place",
            reply: "Listo, quité la excepción y puse Pasta con atún el Sábado 19 dic en la cena.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-19", "slot" => "dinner", "dish_id" => dish2.id }
            ],
            new_dishes: [],
            rules: [
              { "action" => "remove", "rule_id" => "rule-exc-2026-12-19-dinner", "text" => "Comemos en casa el sábado" }
            ]
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "Mejor sí cenamos en casa el sábado, pon pasta")

          expect(msg.proposed_changes.size).to eq(1)
          expect(msg.proposed_changes.first["dish_id"]).to eq(dish2.id)
          expect(chat_session.reload.active_conversation_rules).to eq([])
        end
      end

      it "blocks a dish on a slot covered by an active all_day day_exception rule" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Guard all_day",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-17-all_day",
                "kind" => "day_exception",
                "date" => "2026-12-17",
                "date_label" => "Jueves 17 dic",
                "slot" => "all_day",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Jueves fuera de casa"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "plan_slot",
            proposal_action: "create_new",
            reply: "Propongo Pollo guisado el Jueves 17 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-17", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: []
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "Pon pollo el jueves")

          expect(msg.proposed_changes).to eq([])
          expect(msg.content).to include("Jue 17 · Fuera de casa")
          expect(msg.content).to include("×")
        end
      end

      it "blocks a dish in the same turn when Gemini emits both an all_day exception rule and a conflicting dish" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(title: "Contradicción mismo turno")

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "create_new",
            reply: "Anotado para el Jueves 17 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-17", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: [
              {
                "action" => "add",
                "kind" => "day_exception",
                "date" => "2026-12-17",
                "slot" => "all_day",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Jueves fuera de casa"
              }
            ]
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "El jueves comemos fuera")

          expect(msg.proposed_changes).to eq([])
          expect(chat_session.reload.active_conversation_rules.size).to eq(1)
          expect(msg.content).to include("Jue 17 · Fuera de casa")
        end
      end

      it "allows scheduling a dish on the freed slot when a turn narrows an existing all_day rule to a single slot" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Reducir all_day a solo cena",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-all_day",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "all_day",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado fuera de casa"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "refine_in_place",
            reply: "Listo, el Sábado 19 dic almuerzan Pollo guisado en casa y solo cenan fuera.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-19", "slot" => "lunch", "dish_id" => dish1.id },
              {
                "date" => "2026-12-19",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              }
            ],
            new_dishes: [],
            rules: [
              {
                "action" => "add",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "slot" => "dinner",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado cena fuera de casa"
              }
            ]
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "El sábado sí almorzamos pollo en casa, solo cenamos fuera")

          expect(msg.proposed_changes.map { |c| [ c["slot"], c["entry_type"] ] }).to eq([ [ "lunch", "dish" ], [ "dinner", "exception" ] ])
          expect(msg.content).not_to include("Omití platos")
          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.map { |r| r["id"] }).to eq([ "rule-exc-2026-12-19-dinner" ])
        end
      end

      it "derives both per-slot rules when splitting an existing all_day exception into two different slot exceptions with rules: []" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Dividir all_day sin reglas en turno",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-all_day",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "all_day",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado fuera de casa"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "refine_in_place",
            reply: "Actualizado el Sábado 19 dic: almuerzo fuera y cena con pizza pedida.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-19",
                "slot" => "lunch",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              },
              {
                "date" => "2026-12-19",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "delivery",
                "exception_label" => "Pedido · Pizza"
              }
            ],
            new_dishes: [],
            rules: []
          )

          service_with_client.converse!(session: chat_session, user_message: "El sábado en el almuerzo seguimos fuera, pero en la cena pedimos pizza")

          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.map { |r| r["id"] }).to contain_exactly(
            "rule-exc-2026-12-19-lunch",
            "rule-exc-2026-12-19-dinner"
          )
        end
      end

      it "derives the sibling per-slot rule when Gemini narrows an existing all_day rule with only one per-slot rule in rules" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Dividir all_day con una regla de Gemini",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-all_day",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "all_day",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado fuera de casa"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "refine_in_place",
            reply: "Actualizado el Sábado 19 dic: almuerzo fuera y cena con pizza pedida.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              {
                "date" => "2026-12-19",
                "slot" => "lunch",
                "entry_type" => "exception",
                "exception_kind" => "eating_out",
                "exception_label" => "Fuera de casa"
              },
              {
                "date" => "2026-12-19",
                "slot" => "dinner",
                "entry_type" => "exception",
                "exception_kind" => "delivery",
                "exception_label" => "Pedido · Pizza"
              }
            ],
            new_dishes: [],
            rules: [
              {
                "action" => "add",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "slot" => "dinner",
                "exception_kind" => "delivery",
                "label" => "Pedido · Pizza",
                "text" => "Sábado cena pizza"
              }
            ]
          )

          service_with_client.converse!(session: chat_session, user_message: "El sábado en el almuerzo seguimos fuera, pero en la cena pedimos pizza")

          persisted_rules = chat_session.reload.active_conversation_rules
          expect(persisted_rules.map { |r| r["id"] }).to contain_exactly(
            "rule-exc-2026-12-19-lunch",
            "rule-exc-2026-12-19-dinner"
          )
        end
      end

      it "preserves unrelated in-place refined new_dishes when another slot in the turn is blocked by an active exception" do
        travel_to Date.new(2026, 12, 14) do
          chat_session = AiChatSession.create!(
            title: "Preservar plato refinado",
            conversation_rules: [
              {
                "id" => "rule-exc-2026-12-19-dinner",
                "kind" => "day_exception",
                "date" => "2026-12-19",
                "date_label" => "Sábado 19 dic",
                "slot" => "dinner",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "Sábado cena fuera"
              }
            ]
          )

          allow(gemini_client).to receive(:generate_intent_response).and_return(
            intent: "adjust_partial",
            proposal_action: "refine_in_place",
            reply: "Quité el jengibre del Pollo al curry y propuse Tacos de carne el Sábado 19 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-19", "slot" => "dinner", "dish_id" => nil, "new_dish_name" => "Tacos de carne" }
            ],
            new_dishes: [
              {
                "id" => "new_1",
                "name" => "Pollo al curry",
                "categories" => [ "Lunch" ],
                "ingredients" => [
                  { "name" => "Pollo", "supermarket_section" => "Carnicería", "suggested_quantity" => "200 g" }
                ]
              },
              {
                "id" => "new_2",
                "name" => "Tacos de carne",
                "categories" => [ "Dinner" ],
                "ingredients" => [
                  { "name" => "Tortillas", "supermarket_section" => "Víveres", "suggested_quantity" => "2 unidades" }
                ]
              }
            ],
            rules: []
          )

          msg = service_with_client.converse!(session: chat_session, user_message: "Quita el jengibre del curry y pon tacos el sábado en la cena")

          expect(msg.proposed_changes).to eq([])
          expect(msg.proposed_dishes.map { |d| d["name"] }).to eq([ "Pollo al curry" ])
          expect(msg.content).to include("Sáb 19 cena · Fuera de casa")
        end
      end
    end
  end

  describe "FIX-07 profile suggestion no-save-claim guard" do
    let(:chat_session) { AiChatSession.create!(title: "Alergias sin confirmar") }
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it "instructs Gemini in the system prompt never to claim a diet profile preference was saved" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        captured_instruction = nil
        allow(gemini_client).to receive(:generate_intent_response) do |args|
          captured_instruction = args[:system_instruction]
          {
            intent: "ask_today",
            proposal_action: "keep_unchanged",
            reply: "Detecté la alergia al camarón; confírmala en la tarjeta de abajo para guardarla en tu perfil.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [],
            new_dishes: [],
            rules: [],
            profile_suggestions: [ { "kind" => "allergy", "text" => "camarón" } ]
          }
        end

        service_with_client.converse!(session: chat_session, user_message: "En casa somos alérgicos al camarón")

        expect(captured_instruction).to include("does NOT save")
        expect(captured_instruction).to match(/NEVER write in `reply` that you saved/i)
      end
    end

    it "strips false save claims in converse! before persisting the assistant message and keeps diet_guidelines untouched" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        allow(gemini_client).to receive(:generate_intent_response).and_return(
          intent: "adjust_partial",
          proposal_action: "create_new",
          reply: "Listo, propongo Carne molida con papas para el almuerzo del Martes 15 dic y dejé la cena del Sábado 19 dic como Fuera de casa. He guardado la alergia al camarón en tu perfil.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id },
            { "date" => "2026-12-19", "slot" => "dinner", "entry_type" => "exception", "exception_kind" => "eating_out", "exception_label" => "Fuera de casa" }
          ],
          new_dishes: [],
          rules: [],
          profile_suggestions: [ { "kind" => "allergy", "text" => "camarón" } ]
        )

        msg = service_with_client.converse!(
          session: chat_session,
          user_message: "Pon carne molida para mañana, el sábado comemos fuera y somos alérgicos al camarón"
        )

        expect(msg.content).to include("Martes 15 dic")
        expect(msg.content).to include("Fuera de casa")
        expect(msg.content).not_to include("He guardado")
        expect(msg.content).to include(I18n.t("ai_chat_sessions.profile_suggestions.pending_confirmation_notice"))
        expect(msg.profile_suggestions.first["status"]).to eq("pending")
        expect(HouseholdSetting.current.diet_guidelines.to_s).not_to include("camarón")
      end
    end

    it "strips false save claims in generate_menu! as well" do
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        allow(gemini_client).to receive(:generate_intent_response).and_return(
          intent: "plan_full_week",
          proposal_action: "create_new",
          reply: "Aquí tienes tu menú semanal del Lunes 14 dic. Guardé tu alergia al camarón en tu perfil de dieta.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-14", "slot" => "lunch", "dish_id" => dish1.id }
          ],
          new_dishes: [],
          rules: [],
          profile_suggestions: [ { "kind" => "allergy", "text" => "camarón" } ]
        )

        msg = service_with_client.generate_menu!(session: chat_session)

        expect(msg.content).to include("Lunes 14 dic")
        expect(msg.content).not_to include("Guardé tu alergia")
        expect(msg.content).to include(I18n.t("ai_chat_sessions.profile_suggestions.pending_confirmation_notice"))
      end
    end
  end
end
