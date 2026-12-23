require "rails_helper"

RSpec.describe "AI Chat Async Send & In-Place Micro-Actions (FEAT-30)", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:dish_chicken) { Dish.create!(name: "Pollo guisado", categories: [ "Lunch", "Dinner" ]) }
  let!(:dish_pasta) { Dish.create!(name: "Pasta con atún", categories: [ "Lunch", "Dinner" ]) }
  let!(:chat_session) { AiChatSession.create!(title: "Chat Async", mode: "menu", week_start_date: Date.new(2026, 12, 14)) }
  let(:json_headers) { { "ACCEPT" => "application/json" } }

  around do |example|
    travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
      example.run
    end
  end

  describe "POST /ai_chat_sessions/:ai_chat_session_id/ai_chat_messages (JSON)" do
    it "returns rendered thread, rules strip, and pending bar HTML fragments on success" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "plan_slot",
          proposal_action: "create_new",
          reply: "Propongo Pollo guisado para la cena del Martes 15 dic.",
          needs_clarification: false,
          quick_replies: [ "Cambiar por pasta", "Agregar almuerzo" ],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "dinner", "dish_id" => dish_chicken.id }
          ],
          new_dishes: [],
          rules: [
            {
              "action" => "add",
              "kind" => "week_constraint",
              "label" => "Sin cerdo",
              "text" => "Sin cerdo esta semana"
            }
          ]
        }
      )

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Pollo el martes y sin cerdo" } },
           headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["has_active_proposal"]).to be(true)
      expect(payload["active_proposal_id"]).to eq(chat_session.reload.active_proposal.id)
      expect(payload["thread_html"]).to include("Pollo el martes y sin cerdo")
      expect(payload["thread_html"]).to include("Propongo Pollo guisado")
      expect(payload["thread_html"]).to include("living-proposal-card")
      expect(payload["thread_html"]).to include("Cambiar por pasta")
      expect(payload["rules_strip_html"]).to include("Sin cerdo")
      expect(payload["pending_bar_html"]).to include("copilot-pending-jump-bar")
      expect(payload["composer_placeholder"]).to eq(I18n.t("ai_chat_sessions.refinement_placeholder"))
    end

    it "renders the derived day_exception rule chip in rules_strip_html when a mixed dish + exception turn returns rules: [] and allows removing it via ×" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "adjust_partial",
          proposal_action: "create_new",
          reply: "Anotado: Pollo guisado el Martes 15 dic al almuerzo y el Sábado 19 dic cenan fuera.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => dish_chicken.id },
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
      )

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Pon pollo mañana al almuerzo, el sábado en la cena comemos fuera y somos alérgicos al camarón" } },
           headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["rules_strip_html"]).to include("copilot-rules-strip")
      expect(payload["rules_strip_html"]).to include("rule-exc-2026-12-19-dinner")
      expect(payload["rules_strip_html"]).to include("Sáb 19 cena · Fuera de casa")

      delete remove_rule_ai_chat_session_path(chat_session),
             params: { rule_id: "rule-exc-2026-12-19-dinner" },
             headers: json_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["rules_strip_html"].strip).to eq("")
      expect(chat_session.reload.active_conversation_rules).to eq([])
    end

    it "returns 422 JSON when content is blank" do
      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "   " } },
           headers: json_headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["ok"]).to be(false)
      expect(response.parsed_body["error"]).to eq(I18n.t("ai_chat_messages.controller.blank_message"))
    end

    it "returns 502 JSON on GeminiClient::ApiError without losing persisted state" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_raise(GeminiClient::ApiError, "upstream timeout")

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Hola" } },
           headers: json_headers

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body["ok"]).to be(false)
      expect(response.parsed_body["error"]).to eq(I18n.t("ai_chat_messages.controller.api_error"))
    end

    it "returns 503 JSON on GeminiClient::ConfigurationError" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_raise(GeminiClient::ConfigurationError, "missing key")

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Hola" } },
           headers: json_headers

      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body["ok"]).to be(false)
      expect(response.parsed_body["error"]).to eq(I18n.t("ai_chat_messages.controller.missing_api_key"))
    end
  end

  describe "PATCH /ai_chat_sessions/:ai_chat_session_id/proposals/:id/toggle_change" do
    let!(:assistant_msg) { chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta lista.") }
    let!(:proposal) do
      AiChatProposal.create!(
        ai_chat_session: chat_session,
        ai_chat_message: assistant_msg,
        status: "active",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-lunch",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "lunch",
            "dish_id" => dish_chicken.id,
            "dish_name" => dish_chicken.name
          },
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => dish_pasta.id,
            "dish_name" => dish_pasta.name
          }
        ]
      )
    end

    it "persists slot selection in JSON and reflects unchecked state on subsequent GET /ai_chat" do
      patch toggle_change_ai_chat_session_proposal_path(chat_session, proposal),
            params: { change_id: "chg-2026-12-15-dinner", selected: false },
            headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["change_id"]).to eq("chg-2026-12-15-dinner")
      expect(payload["selected"]).to be(false)
      expect(payload["selected_count"]).to eq(1)
      expect(payload["total_count"]).to eq(2)

      get ai_chat_path
      expect(response).to have_http_status(:ok)
      doc = Nokogiri::HTML(response.body)
      lunch_cb = doc.at_css('input.living-proposal-checkbox[value="chg-2026-12-15-lunch"]')
      dinner_cb = doc.at_css('input.living-proposal-checkbox[value="chg-2026-12-15-dinner"]')
      expect(lunch_cb["checked"]).to be_present
      expect(dinner_cb["checked"]).to be_nil
      expect(doc.at_css("[data-proposal-count]").text.strip).to eq(I18n.t("ai_chat_sessions.proposals.selected_count.one"))
    end

    it "returns 404 JSON for unknown change_id, 422 JSON when selected is omitted, and 409 JSON for inactive proposal" do
      patch toggle_change_ai_chat_session_proposal_path(chat_session, proposal),
            params: { change_id: "chg-2026-12-15-lunch" },
            headers: json_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["ok"]).to be(false)

      patch toggle_change_ai_chat_session_proposal_path(chat_session, proposal),
            params: { change_id: "chg-nonexistent", selected: false },
            headers: json_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["ok"]).to be(false)

      proposal.update!(status: "discarded")
      patch toggle_change_ai_chat_session_proposal_path(chat_session, proposal),
            params: { change_id: "chg-2026-12-15-lunch", selected: false },
            headers: json_headers
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["ok"]).to be(false)
    end

    it "redirects back to ai_chat_path for HTML requests" do
      patch toggle_change_ai_chat_session_proposal_path(chat_session, proposal),
            params: { change_id: "chg-2026-12-15-lunch", selected: false }

      expect(response).to redirect_to(ai_chat_path)
      expect(proposal.reload.selected_changes_count).to eq(1)
    end
  end

  describe "DELETE /ai_chat_sessions/:ai_chat_session_id/proposals/:id/remove_new_dish (JSON)" do
    let!(:assistant_msg) { chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta con plato nuevo.") }
    let!(:proposal) do
      AiChatProposal.create!(
        ai_chat_session: chat_session,
        ai_chat_message: assistant_msg,
        status: "active",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-lunch",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "lunch",
            "dish_id" => dish_chicken.id,
            "dish_name" => dish_chicken.name
          },
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => nil,
            "dish_name" => "Tacos de pescado",
            "new_dish_id" => "new_1",
            "new_dish_name" => "Tacos de pescado"
          }
        ],
        proposed_dishes: [
          {
            "id" => "new_1",
            "name" => "Tacos de pescado",
            "categories" => [ "Dinner" ],
            "ingredients" => []
          }
        ]
      )
    end

    it "returns updated card_html and pending_bar_html in JSON without redirecting" do
      delete remove_new_dish_ai_chat_session_proposal_path(chat_session, proposal),
             params: { dish_id: "new_1" },
             headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["proposal_status"]).to eq("active")
      expect(payload["selected_count"]).to eq(1)
      expect(payload["card_html"]).to include("Pollo guisado")
      expect(payload["card_html"]).not_to include("Tacos de pescado")
      expect(payload["pending_bar_html"]).to include("copilot-pending-jump-bar")
    end

    it "returns discarded history pill HTML when removing the last dish empties the proposal" do
      proposal.update!(proposed_changes: [ proposal.proposed_changes.last ])

      delete remove_new_dish_ai_chat_session_proposal_path(chat_session, proposal),
             params: { dish_id: "new_1" },
             headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["proposal_status"]).to eq("discarded")
      expect(payload["card_html"]).to include("living-proposal-history-pill")
      expect(payload["pending_bar_html"].strip).to eq("")
      expect(payload["composer_placeholder"]).to eq(I18n.t("ai_chat_sessions.message_placeholder"))
    end
  end

  describe "DELETE /ai_chat_sessions/:id/remove_rule (JSON)" do
    before do
      chat_session.update!(
        conversation_rules: [
          {
            "id" => "rule-wk-abc123",
            "kind" => "week_constraint",
            "label" => "Sin cerdo",
            "text" => "Sin cerdo esta semana"
          }
        ]
      )
    end

    it "removes the rule and returns updated rules_strip_html in JSON" do
      delete remove_rule_ai_chat_session_path(chat_session),
             params: { rule_id: "rule-wk-abc123" },
             headers: json_headers

      expect(response).to have_http_status(:ok)
      payload = response.parsed_body
      expect(payload["ok"]).to be(true)
      expect(payload["rule_id"]).to eq("rule-wk-abc123")
      expect(payload["rules_count"]).to eq(0)
      expect(payload["rules_strip_html"].strip).to eq("")
      expect(chat_session.reload.active_conversation_rules).to eq([])
    end

    it "returns 404 JSON when the rule does not exist" do
      delete remove_rule_ai_chat_session_path(chat_session),
             params: { rule_id: "rule-missing" },
             headers: json_headers

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["ok"]).to be(false)
    end
  end

  describe "Guest access protection for JSON endpoints", unauthenticated: true do
    let!(:proposal) do
      AiChatProposal.create!(
        ai_chat_session: chat_session,
        status: "active",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => dish_chicken.id,
            "dish_name" => dish_chicken.name
          }
        ],
        proposed_dishes: [
          { "id" => "new_1", "name" => "Tacos", "categories" => [ "Dinner" ], "ingredients" => [] }
        ]
      )
    end

    before do
      chat_session.update!(
        conversation_rules: [
          { "id" => "rule-wk-1", "kind" => "week_constraint", "label" => "Sin cerdo", "text" => "Sin cerdo" }
        ]
      )
    end

    it "returns 401 JSON with redirect_url and performs zero DB writes for unauthenticated JSON calls" do
      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Hola" } },
           headers: json_headers
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["redirect_url"]).to eq(new_session_path)
      expect(chat_session.ai_chat_messages.count).to eq(0)

      patch toggle_change_ai_chat_session_proposal_path(chat_session, proposal),
            params: { change_id: "chg-2026-12-15-dinner", selected: false },
            headers: json_headers
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["redirect_url"]).to eq(new_session_path)
      expect(proposal.reload.proposed_changes.first["selected"]).to be_nil

      delete remove_new_dish_ai_chat_session_proposal_path(chat_session, proposal),
             params: { dish_id: "new_1" },
             headers: json_headers
      expect(response).to have_http_status(:unauthorized)
      expect(proposal.reload.proposed_dishes.size).to eq(1)

      delete remove_rule_ai_chat_session_path(chat_session),
             params: { rule_id: "rule-wk-1" },
             headers: json_headers
      expect(response).to have_http_status(:unauthorized)
      expect(chat_session.reload.active_conversation_rules.size).to eq(1)
    end

    it "redirects unauthenticated wildcard Accept */* requests to HTML login instead of returning JSON" do
      get ai_chat_path, headers: { "ACCEPT" => "*/*" }

      expect(response).to redirect_to(new_session_path)
    end
  end
end
