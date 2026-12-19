require "rails_helper"

RSpec.describe "AI Chat Mixed-Horizon Partial Proposals (FIX-09)", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:dish_chicken) { Dish.create!(name: "Pollo con arroz blanco y coliflor", categories: [ "Lunch", "Dinner" ]) }
  let!(:dish_lentils) { Dish.create!(name: "Lentejas con pollo", categories: [ "Lunch", "Dinner" ]) }
  let!(:chat_session) { AiChatSession.create!(title: "Chat Horizonte Mixto", mode: "menu", week_start_date: Date.new(2026, 12, 14)) }
  let(:json_headers) { { "ACCEPT" => "application/json" } }

  around do |example|
    travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
      example.run
    end
  end

  describe "POST /ai_chat_sessions/:ai_chat_session_id/ai_chat_messages" do
    it "renders a living proposal card for valid dates and a partial notice naming omitted out-of-horizon dates (JSON)" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "decline_out_of_horizon",
          reply: "Solo puedo planificar hasta el Domingo 27 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish_chicken.id },
            { "date" => "2026-12-28", "slot" => "lunch", "dish_id" => dish_lentils.id }
          ],
          new_dishes: [],
          rules: [],
          out_of_horizon_requests: [ "2026-12-28" ]
        }
      )

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Propón Pollo el domingo 27 de diciembre y Lentejas el lunes 28 de diciembre" } },
           headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["has_active_proposal"]).to be(true)
      expect(payload["thread_html"]).to include("living-proposal-card")
      expect(payload["thread_html"]).to include("Pollo con arroz blanco y coliflor")
      expect(payload["thread_html"]).to include("Domingo 27 dic")
      expect(payload["thread_html"]).to include(
        I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Lunes 28 dic", max_date: "Domingo 27 dic")
      )
      expect(chat_session.reload.active_proposal.proposed_changes.map { |c| c["date"] }).to eq([ "2026-12-27" ])
    end

    it "renders the proposal card and omitted-date notice even if Gemini returns contradictory needs_clarification: true with a declarative reply (JSON)" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "plan_slot",
          reply: "He programado Pollo con arroz blanco y coliflor para el almuerzo de mañana, Martes 15 dic.",
          needs_clarification: true,
          quick_replies: [ "Almuerzo", "Cena" ],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish_chicken.id }
          ],
          new_dishes: [],
          rules: [],
          out_of_horizon_requests: [ "2027-01-15" ]
        }
      )

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Pon pollo a la plancha mañana en el almuerzo y lasaña el 15 de enero de 2027 en la cena" } },
           headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["has_active_proposal"]).to be(true)
      expect(payload["thread_html"]).to include("living-proposal-card")
      expect(payload["thread_html"]).to include("Pollo con arroz blanco y coliflor")
      expect(payload["thread_html"]).to include("Martes 15 dic")
      expect(payload["thread_html"]).to include(
        I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Viernes 15 ene", max_date: "Domingo 27 dic")
      )
      expect(payload["thread_html"]).not_to include("quick-reply-chip")
      expect(chat_session.reload.active_proposal.proposed_changes.map { |c| c["date"] }).to eq([ "2026-12-15" ])
    end

    it "redirects and renders the proposal card and omitted-date notice on HTML submit" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "plan_slot",
          reply: "Propongo Pollo con arroz blanco y coliflor para la cena del Domingo 27 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-27", "slot" => "dinner", "dish_id" => dish_chicken.id }
          ],
          new_dishes: [],
          rules: [],
          out_of_horizon_requests: [ "2026-12-28" ]
        }
      )

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Pollo el 27 dic y lentejas el 28 dic" } }

      expect(response).to redirect_to(ai_chat_path)
      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("living-proposal-card")
      expect(response.body).to include("Domingo 27 dic")
      expect(response.body).to include(
        I18n.t("ai_chat_sessions.intent.partial_out_of_horizon_notice_with_dates", dates: "Lunes 28 dic", max_date: "Domingo 27 dic")
      )
    end

    it "declines without a proposal card when all requested dates are out of horizon (JSON)" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "decline_out_of_horizon",
          reply: "Solo puedo planificar hasta el Domingo 27 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [],
          new_dishes: [],
          rules: [],
          out_of_horizon_requests: [ "2027-01-15" ]
        }
      )

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Lasaña el 15 de enero de 2027" } },
           headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["has_active_proposal"]).to be(false)
      expect(payload["thread_html"]).not_to include("living-proposal-card")
    end

    it "blocks unauthenticated HTML requests with a redirect and zero DB writes", :unauthenticated do
      expect {
        post ai_chat_session_ai_chat_messages_path(chat_session),
             params: { ai_chat_message: { content: "Pollo mañana y lasaña el 15 de enero" } }
      }.not_to change(AiChatMessage, :count)

      expect(response).to redirect_to(new_session_path)
      expect(AiChatProposal.count).to eq(0)
    end

    it "blocks unauthenticated JSON requests with 401 and zero DB writes", :unauthenticated do
      expect {
        post ai_chat_session_ai_chat_messages_path(chat_session),
             params: { ai_chat_message: { content: "Pollo mañana y lasaña el 15 de enero" } },
             headers: json_headers
      }.not_to change(AiChatMessage, :count)

      expect(response).to have_http_status(:unauthorized)
      expect(AiChatProposal.count).to eq(0)
    end
  end
end
