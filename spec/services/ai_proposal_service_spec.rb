require "rails_helper"

RSpec.describe AiProposalService do
  include ActiveSupport::Testing::TimeHelpers

  let(:service) { described_class.new }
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

  let(:horizon) { PlanningHorizon.current }

  describe "#upsert_from_turn!" do
    it "creates a single active proposal and supersedes it when create_new or plan_full_week arrives" do
      msg1 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta 1")
      p1 = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg1,
        intent: "plan_slot",
        proposal_action: "create_new",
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
          }
        ],
        new_dishes: [],
        horizon: horizon
      )

      expect(p1).to be_active
      expect(chat_session.ai_chat_proposals.active.count).to eq(1)

      msg2 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta semanal completa")
      p2 = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg2,
        intent: "plan_full_week",
        proposal_action: "create_new",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-16-lunch",
            "date" => "2026-12-16",
            "day" => "Wednesday",
            "date_label" => "Miércoles 16 dic",
            "slot" => "lunch",
            "dish_id" => dish_pasta.id,
            "dish_name" => dish_pasta.name,
            "new_dish_name" => nil
          }
        ],
        new_dishes: [],
        horizon: horizon
      )

      expect(p1.reload).to be_superseded
      expect(p1.superseded_at).to be_present
      expect(p1.history_summary_line).to eq(I18n.t("ai_chat_sessions.proposals.superseded_summary"))
      expect(p2).to be_active
      expect(chat_session.ai_chat_proposals.active.count).to eq(1)
    end

    it "Rule 1 (minor ingredient missing on catalog dish): keep_unchanged leaves the active proposal untouched" do
      msg1 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta inicial")
      proposal = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg1,
        intent: "plan_slot",
        proposal_action: "create_new",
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
          }
        ],
        new_dishes: [],
        horizon: horizon
      )

      msg2 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Dale, va sin pimentón.")
      returned = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg2,
        intent: "adjust_partial",
        proposal_action: "keep_unchanged",
        proposed_changes: [],
        new_dishes: [],
        horizon: horizon
      )

      expect(returned.id).to eq(proposal.id)
      expect(proposal.reload.proposed_changes.size).to eq(1)
      expect(proposal.proposed_changes.first["dish_id"]).to eq(dish_chicken.id)
      expect(chat_session.ai_chat_proposals.count).to eq(1)
      expect(dish_chicken.reload.dish_ingredients.count).to eq(2)
    end

    it "Rule 2 (main ingredient missing on catalog dish): replaces the dish in the same row in place" do
      msg1 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta inicial")
      proposal = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg1,
        intent: "plan_slot",
        proposal_action: "create_new",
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
          }
        ],
        new_dishes: [],
        horizon: horizon
      )

      msg2 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Cambié Pollo guisado por Pasta con atún el Martes 15 dic.")
      updated = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg2,
        intent: "adjust_partial",
        proposal_action: "refine_in_place",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => dish_pasta.id,
            "dish_name" => dish_pasta.name,
            "new_dish_name" => nil
          }
        ],
        new_dishes: [],
        horizon: horizon
      )

      expect(updated.id).to eq(proposal.id)
      expect(chat_session.ai_chat_proposals.count).to eq(1)
      expect(updated.ai_chat_message_id).to eq(msg2.id)
      expect(updated.proposed_changes.size).to eq(1)
      expect(updated.proposed_changes.first["change_id"]).to eq("chg-2026-12-15-dinner")
      expect(updated.proposed_changes.first["dish_id"]).to eq(dish_pasta.id)
      expect(updated.proposed_changes.first["dish_name"]).to eq("Pasta con atún")
    end

    it "Rule 3 (new dish refinement): edits ingredients and renames the proposed dish in place and updates slot references" do
      msg1 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta con plato nuevo")
      proposal = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg1,
        intent: "plan_slot",
        proposal_action: "create_new",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => nil,
            "dish_name" => "Pollo al jengibre",
            "new_dish_name" => "Pollo al jengibre"
          }
        ],
        new_dishes: [
          {
            "name" => "Pollo al jengibre",
            "categories" => [ "Dinner" ],
            "category" => "Dinner",
            "ingredients" => [
              { "name" => "Pechuga de pollo", "supermarket_section" => "Carnicería", "suggested_quantity" => "250g" },
              { "name" => "Jengibre fresco", "supermarket_section" => "Verdulería", "suggested_quantity" => "10g" }
            ]
          }
        ],
        horizon: horizon
      )

      new_dish_id = proposal.proposed_dishes.first["id"]
      expect(new_dish_id).to eq("new_1")
      expect(proposal.proposed_changes.first["new_dish_id"]).to eq("new_1")

      msg2 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Listo, quité el jengibre y lo ajusté a Pollo salteado con ajo.")
      updated = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg2,
        intent: "adjust_partial",
        proposal_action: "refine_in_place",
        proposed_changes: [],
        new_dishes: [
          {
            "id" => new_dish_id,
            "name" => "Pollo salteado con ajo",
            "categories" => [ "Dinner" ],
            "category" => "Dinner",
            "ingredients" => [
              { "name" => "Pechuga de pollo", "supermarket_section" => "Carnicería", "suggested_quantity" => "250g" },
              { "name" => "Ajo", "supermarket_section" => "Verdulería", "suggested_quantity" => "2 dientes" }
            ]
          }
        ],
        horizon: horizon
      )

      expect(updated.id).to eq(proposal.id)
      expect(updated.proposed_dishes.size).to eq(1)
      expect(updated.proposed_dishes.first["id"]).to eq("new_1")
      expect(updated.proposed_dishes.first["name"]).to eq("Pollo salteado con ajo")
      expect(updated.proposed_dishes.first["ingredients"].map { |i| i["name"] }).to eq([ "Pechuga de pollo", "Ajo" ])
      expect(updated.proposed_changes.size).to eq(1)
      expect(updated.proposed_changes.first["dish_name"]).to eq("Pollo salteado con ajo")
      expect(updated.proposed_changes.first["new_dish_name"]).to eq("Pollo salteado con ajo")
    end

    it "Rule 4 (catalog immutability): strips catalog dishes from new_dishes so catalog recipes are never mutated from chat" do
      msg1 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Ajuste")
      proposal = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg1,
        intent: "plan_slot",
        proposal_action: "create_new",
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
          }
        ],
        new_dishes: [
          {
            "name" => "Pollo guisado",
            "categories" => [ "Dinner" ],
            "ingredients" => [
              { "name" => "Pechuga de pollo", "supermarket_section" => "Carnicería", "suggested_quantity" => "999g" }
            ]
          }
        ],
        horizon: horizon
      )

      expect(proposal.proposed_dishes).to eq([])
      expect(dish_chicken.reload.dish_ingredients.find_by!(ingredient: ing_chicken).suggested_quantity).to eq("250g")
    end

    it "prunes orphaned proposed new dishes when the only slot referencing them is swapped to a catalog dish" do
      msg1 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta con tacos")
      proposal = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg1,
        intent: "plan_slot",
        proposal_action: "create_new",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => nil,
            "dish_name" => "Tacos de pollo",
            "new_dish_name" => "Tacos de pollo"
          }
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
        horizon: horizon
      )

      msg2 = chat_session.ai_chat_messages.create!(role: "assistant", content: "Cambié Tacos de pollo por Pasta con atún.")
      updated = service.upsert_from_turn!(
        session: chat_session,
        assistant_message: msg2,
        intent: "adjust_partial",
        proposal_action: "refine_in_place",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-dinner",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "dinner",
            "dish_id" => dish_pasta.id,
            "dish_name" => dish_pasta.name,
            "new_dish_name" => nil
          }
        ],
        new_dishes: [],
        horizon: horizon
      )

      expect(updated.id).to eq(proposal.id)
      expect(updated.proposed_changes.first["dish_id"]).to eq(dish_pasta.id)
      expect(updated.proposed_dishes).to eq([])
    end
  end

  describe "#apply!" do
    it "applies ONLY checked slots, preserves unchecked slots, marks proposal applied, and keeps session active" do
      MealPlan.create!(date: Date.new(2026, 12, 15), lunch_dish: dish_pasta, dinner_dish: nil)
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
            "dish_name" => dish_chicken.name,
            "new_dish_name" => nil
          },
          {
            "change_id" => "chg-2026-12-16-lunch",
            "date" => "2026-12-16",
            "day" => "Wednesday",
            "date_label" => "Miércoles 16 dic",
            "slot" => "lunch",
            "dish_id" => dish_pasta.id,
            "dish_name" => dish_pasta.name,
            "new_dish_name" => nil
          }
        ],
        proposed_dishes: []
      )

      result = service.apply!(proposal: proposal, selected_change_ids: [ "chg-2026-12-15-dinner" ])

      expect(result[:applied]).to be true
      expect(result[:applied_count]).to eq(1)

      tuesday = MealPlan.find_by!(date: Date.new(2026, 12, 15))
      expect(tuesday.lunch_dish).to eq(dish_pasta)
      expect(tuesday.dinner_dish).to eq(dish_chicken)
      expect(MealPlan.find_by(date: Date.new(2026, 12, 16))).to be_nil

      expect(proposal.reload).to be_applied
      expect(proposal.applied_at).to be_present
      expect(proposal.applied_summary).to include("Martes 15 dic")
      expect(chat_session.reload).to be_active
      expect(chat_session.active_proposal).to be_nil
    end

    it "ignores injected dish_overrides when the proposal has no proposed_dishes" do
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
        ],
        proposed_dishes: []
      )

      expect {
        result = service.apply!(
          proposal: proposal,
          selected_change_ids: [ "chg-2026-12-15-dinner" ],
          dish_overrides: {
            "0" => { "included" => "1", "name" => "Plato Inyectado", "categories" => [ "Dinner" ] }
          }
        )
        expect(result[:applied]).to be true
        expect(result[:created_dishes_count]).to eq(0)
      }.not_to change(Dish, :count)
    end

    it "returns reason: :error when persistence raises ActiveRecord::RecordInvalid" do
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
        ],
        proposed_dishes: []
      )

      allow_any_instance_of(MealPlan).to receive(:save!).and_raise(ActiveRecord::RecordInvalid.new(MealPlan.new))
      result = service.apply!(proposal: proposal, selected_change_ids: [ "chg-2026-12-15-dinner" ])

      expect(result[:applied]).to be false
      expect(result[:reason]).to eq(:error)
      expect(proposal.reload).to be_active
    end
  end

  describe "#remove_new_dish!" do
    it "removes the new dish and cascades removal to any slots referencing it" do
      proposal = AiChatProposal.create!(
        ai_chat_session: chat_session,
        status: "active",
        proposed_changes: [
          {
            "change_id" => "chg-2026-12-15-lunch",
            "date" => "2026-12-15",
            "day" => "Tuesday",
            "date_label" => "Martes 15 dic",
            "slot" => "lunch",
            "dish_id" => dish_chicken.id,
            "dish_name" => dish_chicken.name,
            "new_dish_name" => nil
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

      service.remove_new_dish!(proposal: proposal, dish_id_or_name: "new_1")

      proposal.reload
      expect(proposal).to be_active
      expect(proposal.proposed_dishes).to eq([])
      expect(proposal.proposed_changes.map { |c| c["change_id"] }).to eq([ "chg-2026-12-15-lunch" ])
    end

    it "marks the proposal discarded when removing the last new dish leaves zero changes and zero dishes" do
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
            "dish_id" => nil,
            "dish_name" => "Tacos de pescado",
            "new_dish_id" => "new_1",
            "new_dish_name" => "Tacos de pescado"
          }
        ],
        proposed_dishes: [
          { "id" => "new_1", "name" => "Tacos de pescado", "categories" => [ "Dinner" ], "ingredients" => [] }
        ]
      )

      service.remove_new_dish!(proposal: proposal, dish_id_or_name: "new_1")

      expect(proposal.reload).to be_discarded
      expect(chat_session.reload.active_proposal).to be_nil
    end
  end

  describe "#apply! with exception slots (FEAT-28)" do
    it "writes exception slots to MealPlan clearing any prior dish and keeps session conversation_rules intact" do
      existing = MealPlan.create!(date: Date.new(2026, 12, 17), lunch_dish: dish_chicken, dinner_dish: dish_pasta)
      chat_session.update!(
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
          }
        ]
      )
      proposal = AiChatProposal.create!(
        ai_chat_session: chat_session,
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
          },
          {
            "change_id" => "chg-2026-12-17-dinner",
            "date" => "2026-12-17",
            "day" => "Thursday",
            "date_label" => "Jueves 17 dic",
            "slot" => "dinner",
            "entry_type" => "exception",
            "exception_kind" => "delivery",
            "exception_label" => "Pedido · Pizza",
            "dish_id" => nil,
            "dish_name" => "Pedido · Pizza"
          }
        ],
        proposed_dishes: []
      )

      result = service.apply!(proposal: proposal, selected_change_ids: [ "chg-2026-12-17-lunch", "chg-2026-12-17-dinner" ])
      expect(result[:applied]).to be(true)
      expect(result[:applied_count]).to eq(2)

      existing.reload
      expect(existing.lunch_dish_id).to be_nil
      expect(existing.lunch_exception_kind).to eq("eating_out")
      expect(existing.lunch_exception_label).to eq("Fuera de casa")
      expect(existing.dinner_dish_id).to be_nil
      expect(existing.dinner_exception_kind).to eq("delivery")
      expect(existing.dinner_exception_label).to eq("Pedido · Pizza")
      expect(existing.active_dishes).to eq([])

      # Rules survive apply within the same session
      expect(chat_session.reload.conversation_rules.size).to eq(1)
    end
  end

  describe "#toggle_change! (FEAT-30)" do
    let!(:proposal) do
      AiChatProposal.create!(
        ai_chat_session: chat_session,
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

    it "persists selected=false and selected=true on the matching slot change" do
      result = service.toggle_change!(proposal: proposal, change_id: "chg-2026-12-15-dinner", selected: false)
      expect(result[:found]).to be(true)
      expect(result[:selected]).to be(false)
      expect(result[:selected_count]).to eq(1)
      expect(result[:total_count]).to eq(2)

      proposal.reload
      dinner = proposal.proposed_changes.find { |c| c["change_id"] == "chg-2026-12-15-dinner" }
      expect(dinner["selected"]).to be(false)
      expect(proposal.selected_changes_count).to eq(1)

      reselected = service.toggle_change!(proposal: proposal, change_id: "chg-2026-12-15-dinner", selected: true)
      expect(reselected[:found]).to be(true)
      expect(reselected[:selected]).to be(true)
      expect(reselected[:selected_count]).to eq(2)
    end

    it "returns distinct reasons when change_id is unknown vs when proposal is not active" do
      missing = service.toggle_change!(proposal: proposal, change_id: "chg-missing", selected: false)
      expect(missing[:found]).to be(false)
      expect(missing[:reason]).to eq(:not_found)

      proposal.update!(status: "discarded")
      inactive = service.toggle_change!(proposal: proposal, change_id: "chg-2026-12-15-lunch", selected: false)
      expect(inactive[:found]).to be(false)
      expect(inactive[:reason]).to eq(:not_active)
    end

    it "respects persisted selected=false slots when apply! is called without explicit selected_change_ids" do
      service.toggle_change!(proposal: proposal, change_id: "chg-2026-12-15-dinner", selected: false)

      result = service.apply!(proposal: proposal)
      expect(result[:applied]).to be(true)
      expect(result[:applied_count]).to eq(1)

      plan = MealPlan.find_by!(date: Date.new(2026, 12, 15))
      expect(plan.lunch_dish_id).to eq(dish_chicken.id)
      expect(plan.dinner_dish_id).to be_nil
    end

    it "preserves unchecked selected=false slots across refine_in_place turns" do
      service.toggle_change!(proposal: proposal, change_id: "chg-2026-12-15-lunch", selected: false)
      assistant_msg = chat_session.ai_chat_messages.create!(role: "assistant", content: "Cambié la cena.")

      service.upsert_from_turn!(
        session: chat_session,
        assistant_message: assistant_msg,
        intent: "adjust_partial",
        proposal_action: "refine_in_place",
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
        new_dishes: [],
        horizon: horizon
      )

      proposal.reload
      lunch = proposal.proposed_changes.find { |c| c["change_id"] == "chg-2026-12-15-lunch" }
      dinner = proposal.proposed_changes.find { |c| c["change_id"] == "chg-2026-12-15-dinner" }
      expect(lunch["selected"]).to be(false)
      expect(dinner["selected"]).not_to be(false)
    end
  end
end
