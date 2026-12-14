require "rails_helper"

RSpec.describe "Living Proposal & In-Place Refinement", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:ing_chicken) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería") }
  let!(:ing_paprika) { Ingredient.create!(name: "Pimentón", supermarket_section: "Verdulería") }
  let!(:dish_chicken) do
    dish = Dish.create!(name: "Pollo guisado", categories: [ "Lunch", "Dinner" ])
    DishIngredient.create!(dish: dish, ingredient: ing_chicken, suggested_quantity: "250g")
    DishIngredient.create!(dish: dish, ingredient: ing_paprika, suggested_quantity: "1/2 unidad")
    dish
  end
  let!(:dish_pasta) { Dish.create!(name: "Pasta con atún", categories: [ "Lunch", "Dinner" ]) }
  let!(:chat_session) { AiChatSession.create!(title: "Plan vivo", mode: "menu", week_start_date: Date.new(2026, 12, 14)) }

  around do |example|
    travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
      example.run
    end
  end

  describe "Living proposal card rendering and in-place refinement" do
    it "never shows more than one active proposal card, refines rows in place, and renders zero nested forms" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "plan_slot",
          proposal_action: "create_new",
          reply: "Propongo Pollo guisado para la cena del Martes 15 dic y Tacos de pollo para el Miércoles 16 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "dinner", "dish_id" => dish_chicken.id },
            { "date" => "2026-12-16", "slot" => "dinner", "dish_id" => nil, "new_dish_name" => "Tacos de pollo" }
          ],
          new_dishes: [
            {
              "name" => "Tacos de pollo",
              "categories" => [ "Dinner" ],
              "ingredients" => [
                { "name" => "Tortillas", "supermarket_section" => "Panadería", "suggested_quantity" => "4 unidades" }
              ]
            }
          ],
          rules: []
        },
        {
          intent: "adjust_partial",
          proposal_action: "refine_in_place",
          reply: "Cambié Pollo guisado por Pasta con atún para la cena del Martes 15 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner", "dish_id" => dish_pasta.id }
          ],
          new_dishes: [],
          rules: []
        }
      )

      post ai_chat_session_ai_chat_messages_path(chat_session), params: {
        ai_chat_message: { content: "Pollo guisado el martes y tacos de pollo el miércoles en la cena" }
      }
      expect(chat_session.ai_chat_proposals.active.count).to eq(1)

      post ai_chat_session_ai_chat_messages_path(chat_session), params: {
        ai_chat_message: { content: "No tengo pollo para el martes" }
      }
      expect(chat_session.ai_chat_proposals.count).to eq(1)
      expect(chat_session.ai_chat_proposals.active.count).to eq(1)

      get ai_chat_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.css("form form")).to be_empty
      expect(doc.css(".living-proposal-card").size).to eq(1)
      expect(doc.css(".copilot-back-discussion-bar")).to be_empty
      expect(response.body).to include("Pasta con atún")
      expect(response.body).to include("Tacos de pollo")
      expect(doc.css('input[type="checkbox"][name="change_ids[]"]').size).to eq(2)
    end

    it "honors keep_unchanged even if Gemini echoes changes and resolves new_dish_id-only references" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        {
          intent: "plan_slot",
          proposal_action: "create_new",
          reply: "Propongo Pollo al jengibre para el Martes 15 dic.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "dinner", "dish_id" => nil, "new_dish_id" => "new_1", "new_dish_name" => nil }
          ],
          new_dishes: [
            {
              "id" => "new_1",
              "name" => "Pollo al jengibre",
              "categories" => [ "Dinner" ],
              "ingredients" => [
                { "name" => "Pechuga de pollo", "supermarket_section" => "Carnicería", "suggested_quantity" => "250g" }
              ]
            }
          ],
          rules: []
        },
        {
          intent: "adjust_partial",
          proposal_action: "keep_unchanged",
          reply: "Dale, va sin pimentón.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-16", "slot" => "lunch", "dish_id" => dish_pasta.id }
          ],
          new_dishes: [],
          rules: []
        }
      )

      post ai_chat_session_ai_chat_messages_path(chat_session), params: {
        ai_chat_message: { content: "Pollo al jengibre el martes en la cena" }
      }
      proposal = chat_session.reload.active_proposal
      expect(proposal.proposed_changes.size).to eq(1)
      expect(proposal.proposed_changes.first["dish_name"]).to eq("Pollo al jengibre")

      post ai_chat_session_ai_chat_messages_path(chat_session), params: {
        ai_chat_message: { content: "No tengo pimentón" }
      }
      expect(proposal.reload.proposed_changes.size).to eq(1)
      expect(chat_session.reload.proposed_changes.size).to eq(1)
      expect(chat_session.ai_chat_messages.last.proposed_changes).to eq([])
    end

    it "renders an unattached active proposal even when the session has zero chat messages" do
      AiChatProposal.create!(
        ai_chat_session: chat_session,
        ai_chat_message: nil,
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
        ]
      )

      get ai_chat_path
      expect(response).to have_http_status(:ok)
      doc = Nokogiri::HTML(response.body)
      expect(doc.css(".living-proposal-card").size).to eq(1)
    end
  end

  describe "POST /ai_chat_sessions/:ai_chat_session_id/proposals/:id/apply" do
    it "applies only checked slots, keeps the conversation open in /ai_chat, and shows a 1-line applied history pill" do
      assistant_msg = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta para martes y miércoles.")
      proposal = AiChatProposal.create!(
        ai_chat_session: chat_session,
        ai_chat_message: assistant_msg,
        status: "active",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => dish_chicken.id,
            "dish_name" => dish_chicken.name,
            "new_dish_name" => nil
          },
          {
            "change_id" => "chg-2026-12-16-dinner",
            "date" => "2026-12-16",
            "day" => "Wednesday",
            "date_label" => "Miércoles 16 dic",
            "slot" => "dinner",
            "dish_id" => dish_pasta.id,
            "dish_name" => dish_pasta.name,
            "new_dish_name" => nil
          }
        ],
        proposed_dishes: []
      )

      post apply_ai_chat_session_proposal_path(chat_session, proposal), params: {
        change_ids: [ "chg-2026-12-15-dinner" ]
      }

      expect(response).to redirect_to(ai_chat_path)
      expect(MealPlan.find_by!(date: Date.new(2026, 12, 15)).dinner_dish).to eq(dish_chicken)
      expect(MealPlan.find_by(date: Date.new(2026, 12, 16))).to be_nil
      expect(chat_session.reload).to be_active
      expect(proposal.reload).to be_applied

      follow_redirect!
      doc = Nokogiri::HTML(response.body)
      expect(doc.css(".living-proposal-card")).to be_empty
      expect(doc.css(".living-proposal-history-pill.is-applied").size).to eq(1)
      expect(doc.at_css(".living-proposal-history-pill.is-applied").text).to include("Martes 15 dic")
    end

    it "redirects back with alert when zero slots are checked" do
      proposal = AiChatProposal.create!(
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
        ]
      )

      post apply_ai_chat_session_proposal_path(chat_session, proposal), params: { change_ids: [] }
      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.proposals.none_selected_alert"))
      expect(proposal.reload).to be_active
    end

    it "safely rejects non-array change_ids and cross-mode pantry sessions" do
      proposal = AiChatProposal.create!(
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
        ]
      )

      post apply_ai_chat_session_proposal_path(chat_session, proposal), params: { change_ids: { injected: "chg-2026-12-15-dinner" } }
      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.proposals.none_selected_alert"))
      expect(proposal.reload).to be_active

      pantry_session = AiChatSession.create!(title: "Despensa", mode: "pantry")
      pantry_proposal = AiChatProposal.create!(ai_chat_session: pantry_session, status: "active")
      delete discard_ai_chat_session_proposal_path(pantry_session, pantry_proposal)
      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.controller.invalid_mode"))
      expect(pantry_proposal.reload).to be_active
    end
  end

  describe "DELETE /ai_chat_sessions/:ai_chat_session_id/proposals/:id/remove_new_dish" do
    it "removes the new dish and any slot referencing it" do
      assistant_msg = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta con plato nuevo.")
      proposal = AiChatProposal.create!(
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
            "ingredients" => [
              { "name" => "Tortillas", "supermarket_section" => "Panadería", "suggested_quantity" => "3 unidades" }
            ]
          }
        ]
      )

      delete remove_new_dish_ai_chat_session_proposal_path(chat_session, proposal), params: { dish_id: "new_1" }

      expect(response).to redirect_to(ai_chat_path)
      proposal.reload
      expect(proposal.proposed_dishes).to eq([])
      expect(proposal.proposed_changes.map { |c| c["change_id"] }).to eq([ "chg-2026-12-15-lunch" ])
    end
  end

  describe "DELETE /ai_chat_sessions/:ai_chat_session_id/proposals/:id/discard" do
    it "discards the active proposal and renders a one-line discarded summary in chat history" do
      assistant_msg = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta temporal.")
      proposal = AiChatProposal.create!(
        ai_chat_session: chat_session,
        ai_chat_message: assistant_msg,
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
        ]
      )

      delete discard_ai_chat_session_proposal_path(chat_session, proposal)
      expect(response).to redirect_to(ai_chat_path)
      expect(proposal.reload).to be_discarded

      follow_redirect!
      doc = Nokogiri::HTML(response.body)
      expect(doc.css(".living-proposal-card")).to be_empty
      expect(doc.css(".living-proposal-history-pill.is-discarded").size).to eq(1)
    end
  end

  describe "Guest access protection", unauthenticated: true do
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
        ]
      )
    end

    it "redirects unauthenticated guests to login for all proposal actions with zero DB mutations" do
      post apply_ai_chat_session_proposal_path(chat_session, proposal), params: { change_ids: [ "chg-2026-12-15-dinner" ] }
      expect(response).to redirect_to(new_session_path)
      expect(proposal.reload).to be_active
      expect(MealPlan.count).to eq(0)

      delete remove_new_dish_ai_chat_session_proposal_path(chat_session, proposal), params: { dish_id: "new_1" }
      expect(response).to redirect_to(new_session_path)
      expect(proposal.reload).to be_active

      delete discard_ai_chat_session_proposal_path(chat_session, proposal)
      expect(response).to redirect_to(new_session_path)
      expect(proposal.reload).to be_active
    end
  end
end
