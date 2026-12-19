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
        expect(msg.content).to include(
          I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Martes 5 ene", max_date: "Domingo 27 dic")
        )
      end
    end

    context "mixed in-horizon and out-of-horizon date requests (FIX-09)" do
      it "instructs Gemini in the system prompt to propose valid dates and only decline when all dates are out of horizon" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          captured_instruction = nil
          allow(gemini_client).to receive(:generate_intent_response) do |args|
            captured_instruction = args[:system_instruction]
            {
              intent: "plan_slot",
              reply: "Propongo Pasta boloñesa para la cena del Domingo 27 dic.",
              needs_clarification: false,
              quick_replies: [],
              proposed_changes: [
                { "date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish2.id }
              ],
              new_dishes: [],
              rules: [],
              out_of_horizon_requests: [ "2026-12-28" ]
            }
          end

          service_with_client.converse!(
            session: chat_session,
            user_message: "Pasta el domingo 27 de diciembre y carne el lunes 28 de diciembre"
          )

          expect(captured_instruction).to include("MIXED-DATE REQUESTS")
          expect(captured_instruction).to include("out_of_horizon_requests")
          expect(captured_instruction).to include("2026-12-28")
          expect(captured_instruction).to include("ONLY when ALL requested dates fall outside HORIZON_CALENDAR")
          expect(captured_instruction).to include("`needs_clarification: false` and `quick_replies: []`")
          expect(captured_instruction).not_to include("If the owner requests any date beyond")
        end
      end

      it "reclassifies decline_out_of_horizon to plan_slot when 1 valid in-horizon change is present alongside an out-of-horizon date" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "decline_out_of_horizon",
            reply: "Lo siento, solo puedo planificar hasta el Domingo 27 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish2.id },
              { "date" => "2026-12-28", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: []
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Pasta el domingo 27 de diciembre y carne el lunes 28 de diciembre"
          )

          expect(msg.intent).to eq("plan_slot")
          expect(msg.proposed_changes.size).to eq(1)
          expect(msg.proposed_changes.first).to include("date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish2.id)
          expect(msg.content).to include("Domingo 27 dic")
          expect(msg.content).to include(
            I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Lunes 28 dic", max_date: "Domingo 27 dic")
          )
          expect(chat_session.reload.active_proposal).to be_present
          expect(chat_session.active_proposal.proposed_changes.map { |c| c["date"] }).to eq([ "2026-12-27" ])
        end
      end

      it "reclassifies decline_out_of_horizon to adjust_partial when multiple valid changes are present alongside out-of-horizon dates" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "decline_out_of_horizon",
            reply: "No puedo planificar enero.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id },
              { "date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish2.id },
              { "date" => "2027-01-15", "slot" => "dinner", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: []
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Carne mañana, pasta el 27 dic y carne el 15 de enero"
          )

          expect(msg.intent).to eq("adjust_partial")
          expect(msg.proposed_changes.map { |c| c["date"] }).to eq([ "2026-12-15", "2026-12-27" ])
          expect(msg.content).to include(
            I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Viernes 15 ene", max_date: "Domingo 27 dic")
          )
        end
      end

      it "appends the partial notice with omitted dates when Gemini omits invalid dates from proposed_changes and lists them in out_of_horizon_requests" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "plan_slot",
            reply: "Propongo Carne molida para el almuerzo del Martes 15 dic. No puedo planificar el 15 de enero.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: [],
            out_of_horizon_requests: [ "2027-01-15" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Pon carne molida mañana en el almuerzo y pasta el 15 de enero"
          )

          expect(msg.intent).to eq("plan_slot")
          expect(msg.proposed_changes.map { |c| c["date"] }).to eq([ "2026-12-15" ])
          expect(msg.content).to include(
            I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Viernes 15 ene", max_date: "Domingo 27 dic")
          )
        end
      end

      it "keeps non-ISO date text in out_of_horizon_requests and ignores dates that are actually inside the horizon" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "plan_slot",
            reply: "Propongo Carne molida para el Martes 15 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: [],
            out_of_horizon_requests: [ "2026-12-20", "dentro de un mes" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Carne mañana y lasaña dentro de un mes"
          )

          expect(msg.content).to include(
            I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "dentro de un mes", max_date: "Domingo 27 dic")
          )
          expect(msg.content).not_to include("Domingo 20 dic")
        end
      end

      it "deduplicates omitted dates reported in both proposed_changes and out_of_horizon_requests" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "adjust_partial",
            reply: "Propongo Pasta boloñesa para el Domingo 27 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish2.id },
              { "date" => "2026-12-28", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: [],
            out_of_horizon_requests: [ "2026-12-28" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Pasta el 27 dic y carne el 28 dic"
          )

          expect(msg.content).to include(
            I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Lunes 28 dic", max_date: "Domingo 27 dic")
          )
          expect(msg.content.scan("Lunes 28 dic").size).to eq(1)
        end
      end

      it "still declines without a proposal when decline_out_of_horizon has no valid dates" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "decline_out_of_horizon",
            reply: "Solo puedo planificar hasta el Domingo 27 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-28", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [
              { "name" => "Lasaña", "categories" => [ "Dinner" ], "ingredients" => [] }
            ],
            rules: [],
            out_of_horizon_requests: [ "2026-12-28" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Lasaña el 28 de diciembre"
          )

          expect(msg.intent).to eq("decline_out_of_horizon")
          expect(msg.proposed_changes).to eq([])
          expect(msg.proposed_dishes).to eq([])
          expect(chat_session.reload.active_proposal).to be_nil
        end
      end

      it "still blocks proposed_changes on clarification turns even when out_of_horizon_requests is present" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "plan_slot",
            reply: "Para el Martes 15 dic, ¿almuerzo o cena?",
            needs_clarification: true,
            quick_replies: [ "Almuerzo", "Cena" ],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: [],
            out_of_horizon_requests: [ "2027-01-15" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Carne mañana y lasaña el 15 de enero"
          )

          expect(msg.needs_clarification?).to be(true)
          expect(msg.proposed_changes).to eq([])
          expect(chat_session.reload.active_proposal).to be_nil
        end
      end

      it "recovers valid proposed_changes and clears quick_replies when Gemini sends contradictory needs_clarification: true on plan_slot with a declarative reply" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "plan_slot",
            reply: "He programado la Carne molida con papas para el almuerzo de mañana, Martes 15 dic.",
            needs_clarification: true,
            quick_replies: [ "Almuerzo", "Cena" ],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: [],
            out_of_horizon_requests: [ "2027-01-15" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Pon carne molida mañana en el almuerzo y lasaña el 15 de enero de 2027 en la cena"
          )

          expect(msg.intent).to eq("plan_slot")
          expect(msg.needs_clarification?).to be(false)
          expect(msg.quick_replies).to eq([])
          expect(msg.proposed_changes.size).to eq(1)
          expect(msg.proposed_changes.first).to include("date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id)
          expect(msg.content).to include("Martes 15 dic")
          expect(msg.content).to include(
            I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Viernes 15 ene", max_date: "Domingo 27 dic")
          )
          expect(chat_session.reload.active_proposal).to be_present
          expect(chat_session.active_proposal.proposed_changes.map { |c| c["date"] }).to eq([ "2026-12-15" ])
        end
      end

      it "recovers valid proposed_changes on adjust_partial when needs_clarification is contradictorily true with a declarative reply" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "adjust_partial",
            reply: "He preparado las opciones para el Martes 15 dic y el Miércoles 16 dic.",
            needs_clarification: true,
            quick_replies: [ "Almuerzo", "Cena" ],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish1.id },
              { "date" => "2026-12-16", "slot" => "dinner", "dish_id" => dish2.id }
            ],
            new_dishes: [],
            rules: [],
            out_of_horizon_requests: [ "2027-01-15" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Carne el martes almuerzo, pasta el miércoles cena y lasaña el 15 de enero"
          )

          expect(msg.intent).to eq("adjust_partial")
          expect(msg.needs_clarification?).to be(false)
          expect(msg.quick_replies).to eq([])
          expect(msg.proposed_changes.map { |c| c["date"] }).to eq([ "2026-12-15", "2026-12-16" ])
          expect(chat_session.reload.active_proposal).to be_present
        end
      end

      it "declines cleanly when contradictory needs_clarification: true contains only out-of-horizon proposed_changes" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "plan_slot",
            reply: "He programado la lasaña para el Viernes 15 ene.",
            needs_clarification: true,
            quick_replies: [ "Almuerzo", "Cena" ],
            proposed_changes: [
              { "date" => "2027-01-15", "slot" => "dinner", "dish_id" => dish2.id }
            ],
            new_dishes: [],
            rules: [],
            out_of_horizon_requests: [ "2027-01-15" ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Lasaña el 15 de enero de 2027 en la cena"
          )

          expect(msg.intent).to eq("decline_out_of_horizon")
          expect(msg.needs_clarification?).to be(false)
          expect(msg.quick_replies).to eq([])
          expect(msg.proposed_changes).to eq([])
          expect(chat_session.reload.active_proposal).to be_nil
        end
      end

      it "keeps valid day_exception rules while rejecting out-of-horizon day_exception rules and naming the omitted date" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "adjust_partial",
            reply: "Anoté la salida del Jueves 17 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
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
                "slot" => "dinner",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "El jueves cenamos fuera"
              },
              {
                "action" => "add",
                "kind" => "day_exception",
                "date" => "2027-01-10",
                "slot" => "all_day",
                "exception_kind" => "eating_out",
                "label" => "Fuera de casa",
                "text" => "El 10 de enero comemos fuera"
              }
            ]
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "El jueves 17 cenamos fuera y el 10 de enero también"
          )

          expect(msg.rules.size).to eq(1)
          expect(msg.rules.first["date"]).to eq("2026-12-17")
          expect(chat_session.reload.conversation_rules.size).to eq(1)
          expect(msg.content).to include(
            I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Domingo 10 ene", max_date: "Domingo 27 dic")
          )
        end
      end

      it "still enforces AllergenGuard on valid in-horizon rows in a mixed-horizon turn and preserves the allergen notice" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          HouseholdSetting.current.update!(diet_guidelines: "Alergia: camarón")
          shrimp_dish = Dish.create!(name: "Arroz con camarones", categories: [ "Lunch" ])

          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "decline_out_of_horizon",
            reply: "Propongo arroz con camarones el Martes 15 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => shrimp_dish.id },
              { "date" => "2026-12-28", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: []
          })

          msg = service_with_client.converse!(
            session: chat_session,
            user_message: "Arroz con camarones mañana y carne el 28 de diciembre"
          )

          expect(msg.proposed_changes).to eq([])
          expect(msg.content).to include("camarón")
          expect(chat_session.reload.active_proposal).to be_nil
        end
      end

      it "never writes MealPlan records for out-of-horizon dates when applying the resulting partial proposal" do
        travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
          allow(gemini_client).to receive(:generate_intent_response).and_return({
            intent: "decline_out_of_horizon",
            reply: "Solo hasta el Domingo 27 dic.",
            needs_clarification: false,
            quick_replies: [],
            proposed_changes: [
              { "date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish2.id },
              { "date" => "2026-12-28", "slot" => "lunch", "dish_id" => dish1.id }
            ],
            new_dishes: [],
            rules: []
          })

          service_with_client.converse!(
            session: chat_session,
            user_message: "Pasta el 27 dic y carne el 28 dic"
          )

          proposal = chat_session.reload.active_proposal
          expect(proposal).to be_present
          result = AiProposalService.new.apply!(proposal: proposal)
          expect(result[:applied]).to be(true)
          expect(MealPlan.find_by(date: Date.new(2026, 12, 27))&.dinner_dish).to eq(dish2)
          expect(MealPlan.where("date > ?", Date.new(2026, 12, 27)).count).to eq(0)
        end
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
