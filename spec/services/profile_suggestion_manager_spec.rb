require "rails_helper"

RSpec.describe ProfileSuggestionManager do
  let(:manager) { described_class.new }
  let!(:session) { AiChatSession.create!(title: "Plan semanal", mode: "menu") }

  describe "#sanitize_turn_suggestions" do
    it "normalizes valid allergy, dislike, and preparation suggestions and strips redundant prefixes" do
      raw = [
        { "kind" => "allergy", "text" => "Alergia: camarón" },
        { "kind" => "dislike", "text" => "pollo con huesos" },
        { "kind" => "preparation", "text" => "el pescado solo al horno o frito, y solo pescado salado" }
      ]

      result = manager.sanitize_turn_suggestions(raw, session: session)

      expect(result.size).to eq(3)
      expect(result[0]).to include("kind" => "allergy", "text" => "camarón", "formatted_line" => "Alergia: camarón", "status" => "pending")
      expect(result[1]).to include("kind" => "dislike", "text" => "pollo con huesos", "formatted_line" => "No nos gusta: pollo con huesos", "status" => "pending")
      expect(result[2]).to include("kind" => "preparation", "text" => "el pescado solo al horno o frito, y solo pescado salado", "formatted_line" => "Preparación: el pescado solo al horno o frito, y solo pescado salado", "status" => "pending")
    end

    it "filters out one-off temporary statements" do
      raw = [
        { "kind" => "dislike", "text" => "hoy no tengo papas" },
        { "kind" => "dislike", "text" => "esta semana sin cerdo" },
        { "kind" => "dislike", "text" => "esta noche no quiero pasta" },
        { "kind" => "dislike", "text" => "se nos acabó el arroz" },
        { "kind" => "dislike", "text" => "me quedé sin tomates" },
        { "kind" => "dislike", "text" => "jengibre fresco" }
      ]

      result = manager.sanitize_turn_suggestions(raw, session: session)
      expect(result.map { |s| s["text"] }).to eq([ "jengibre fresco" ])
    end

    it "strips leading articles on allergy suggestions and collapses embedded newlines" do
      raw = [
        { "kind" => "allergy", "text" => "al camarón\nfresco" }
      ]

      result = manager.sanitize_turn_suggestions(raw, session: session)
      expect(result.size).to eq(1)
      expect(result.first["text"]).to eq("camarón fresco")
      expect(result.first["formatted_line"]).to eq("Alergia: camarón fresco")
    end

    it "filters out suggestions already saved in HouseholdSetting#diet_guidelines" do
      setting = HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón\nNo nos gusta: pollo con huesos")
      raw = [
        { "kind" => "allergy", "text" => "camaron" },
        { "kind" => "dislike", "text" => "Pollo con huesos" },
        { "kind" => "preparation", "text" => "pescado al horno" }
      ]

      result = manager.sanitize_turn_suggestions(raw, session: session, household_setting: setting)
      expect(result.map { |s| s["text"] }).to eq([ "pescado al horno" ])
    end

    it "does not re-offer a suggestion already dismissed or offered in the same session, but allows re-offering in a new session" do
      first_batch = manager.sanitize_turn_suggestions([ { "kind" => "dislike", "text" => "pollo con huesos" } ], session: session)
      msg = session.ai_chat_messages.create!(
        role: "assistant",
        content: "¿Quieres guardar esto?",
        profile_suggestions: first_batch
      )
      manager.dismiss!(session: session, message_id: msg.id, suggestion_id: first_batch.first["id"])

      # Same session: must not offer again
      same_session_retry = manager.sanitize_turn_suggestions([ { "kind" => "dislike", "text" => "pollo con huesos" } ], session: session)
      expect(same_session_retry).to be_empty

      # New session: owner confirmed declined preferences can be suggested again later
      new_session = AiChatSession.create!(title: "Otro chat", mode: "menu")
      new_session_retry = manager.sanitize_turn_suggestions([ { "kind" => "dislike", "text" => "pollo con huesos" } ], session: new_session)
      expect(new_session_retry.size).to eq(1)
      expect(new_session_retry.first["text"]).to eq("pollo con huesos")
    end

    it "caps suggestions at 3 per turn" do
      raw = (1..5).map { |i| { "kind" => "dislike", "text" => "ingrediente #{i}" } }
      result = manager.sanitize_turn_suggestions(raw, session: session)
      expect(result.size).to eq(3)
    end
  end

  describe "#accept! and #dismiss!" do
    let!(:shrimp_ing) { Ingredient.create!(name: "Camarón", supermarket_section: "Carnicería") }
    let!(:shrimp_dish) do
      d = Dish.create!(name: "Arroz con camarón", category: "Lunch")
      DishIngredient.create!(dish: d, ingredient: shrimp_ing, suggested_quantity: "150g")
      d
    end
    let!(:chicken_dish) { Dish.create!(name: "Pollo horneado", category: "Dinner") }

    it "appends the formatted line to HouseholdSetting#diet_guidelines and purges conflicting allergen slots from active proposal" do
      suggestions = manager.sanitize_turn_suggestions([ { "kind" => "allergy", "text" => "camarón" } ], session: session)
      msg = session.ai_chat_messages.create!(role: "assistant", content: "Anotado.", profile_suggestions: suggestions)
      proposal = session.ai_chat_proposals.create!(
        ai_chat_message: msg,
        status: "active",
        proposed_changes: [
          { "change_id" => "chg-2026-12-15-lunch", "date" => "2026-12-15", "slot" => "lunch", "entry_type" => "dish", "dish_id" => shrimp_dish.id, "dish_name" => shrimp_dish.name },
          { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner", "entry_type" => "dish", "dish_id" => chicken_dish.id, "dish_name" => chicken_dish.name }
        ],
        proposed_dishes: []
      )

      result = manager.accept!(session: session, message_id: msg.id, suggestion_id: suggestions.first["id"])

      expect(result[:status]).to eq(:accepted)
      expect(result[:purged_count]).to eq(1)
      expect(HouseholdSetting.current.diet_guidelines).to include("Alergia: camarón")
      expect(msg.reload.profile_suggestions.first["status"]).to eq("accepted")
      expect(proposal.reload.proposed_changes.map { |c| c["dish_id"] }).to eq([ chicken_dish.id ])

      # Second accept returns :already_resolved without duplicating line
      second = manager.accept!(session: session, message_id: msg.id, suggestion_id: suggestions.first["id"])
      expect(second[:status]).to eq(:already_resolved)
      expect(HouseholdSetting.current.diet_guidelines.scan(/Alergia: camarón/).size).to eq(1)
    end

    it "marks suggestion dismissed without writing to HouseholdSetting" do
      suggestions = manager.sanitize_turn_suggestions([ { "kind" => "dislike", "text" => "jengibre fresco" } ], session: session)
      msg = session.ai_chat_messages.create!(role: "assistant", content: "Entendido.", profile_suggestions: suggestions)

      expect {
        result = manager.dismiss!(session: session, message_id: msg.id, suggestion_id: suggestions.first["id"])
        expect(result[:status]).to eq(:dismissed)
      }.not_to change(HouseholdSetting, :count)

      expect(msg.reload.profile_suggestions.first["status"]).to eq("dismissed")
    end

    it "ignores malformed suggestion kinds in AiChatMessage#profile_suggestions_list" do
      msg = session.ai_chat_messages.create!(
        role: "assistant",
        content: "Prueba.",
        profile_suggestions: [
          { "id" => "psug-bad", "kind" => "unknown_kind", "text" => "algo", "status" => "pending" },
          { "id" => "psug-ok", "kind" => "dislike", "text" => "brócoli", "formatted_line" => "No nos gusta: brócoli", "status" => "pending" }
        ]
      )

      expect(msg.profile_suggestions_list.map { |s| s["id"] }).to eq([ "psug-ok" ])
    end
  end
end
