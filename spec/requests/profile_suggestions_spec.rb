require "rails_helper"

RSpec.describe "Diet Profile Suggestions in AI Chat", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:chicken_dish) { Dish.create!(name: "Pollo al horno", category: "Lunch") }
  let!(:shrimp_ing) { Ingredient.create!(name: "Camarón", supermarket_section: "Carnicería") }
  let!(:shrimp_dish) do
    d = Dish.create!(name: "Pasta con camarones", category: "Dinner")
    DishIngredient.create!(dish: d, ingredient: shrimp_ing, suggested_quantity: "150g")
    d
  end
  let!(:chat_session) { AiChatSession.create!(title: "Chat Dieta", mode: "menu") }

  describe "POST /ai_chat_sessions/:id/ai_chat_messages (profile suggestions & allergen guard)" do
    it "renders Variant 1 inline suggestion card with allergy data-confirm and filters out one-off statements" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).and_return(fake_client)
      allow(fake_client).to receive(:generate_intent_response).and_return(
        intent: "ask_today",
        proposal_action: "keep_unchanged",
        reply: "Entendido, evitaré el camarón y las papas por hoy.",
        needs_clarification: false,
        quick_replies: [],
        proposed_changes: [],
        new_dishes: [],
        rules: [],
        profile_suggestions: [
          { "kind" => "allergy", "text" => "camarón" },
          { "kind" => "dislike", "text" => "hoy no tengo papas" }
        ]
      )

      post ai_chat_session_ai_chat_messages_path(chat_session),
           params: { ai_chat_message: { content: "Soy alérgico al camarón y hoy no tengo papas" } }

      expect(response).to redirect_to(ai_chat_path)

      get ai_chat_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.css("form form")).to be_empty

      cards = doc.css(".profile-suggestion-item")
      expect(cards.size).to eq(1)
      expect(cards.first.text).to include("Alergia")
      expect(cards.first.text).to include("camarón")
      expect(cards.first.text).not_to include("papas")

      accept_btn = cards.first.at_css(".profile-suggestion-accept-btn")
      expect(accept_btn).to be_present
      expect(accept_btn["data-confirm"]).to be_present

      dismiss_btn = cards.first.at_css(".profile-suggestion-dismiss-btn")
      expect(dismiss_btn).to be_present
    end

    it "strips false save claims from the assistant bubble until the owner confirms via Sí, guardar (HTML flow)" do
      travel_to Date.new(2026, 12, 14) do
        fake_client = instance_double(GeminiClient)
        allow(GeminiClient).to receive(:new).and_return(fake_client)
        allow(fake_client).to receive(:generate_intent_response).and_return(
          intent: "adjust_partial",
          proposal_action: "create_new",
          reply: "Propongo Pollo al horno para el almuerzo del Martes 15 dic y dejé el Sábado 19 dic como Fuera de casa. He guardado la alergia al camarón en tu perfil.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => chicken_dish.id },
            { "date" => "2026-12-19", "slot" => "dinner", "entry_type" => "exception", "exception_kind" => "eating_out", "exception_label" => "Fuera de casa" }
          ],
          new_dishes: [],
          rules: [],
          profile_suggestions: [
            { "kind" => "allergy", "text" => "camarón" }
          ]
        )

        post ai_chat_session_ai_chat_messages_path(chat_session),
             params: {
               ai_chat_message: {
                 content: "Pon pollo al horno para el almuerzo de mañana, el sábado en la cena comemos fuera, y recuerda que en casa somos alérgicos al camarón"
               }
             }

        expect(response).to redirect_to(ai_chat_path)
        expect(HouseholdSetting.current.diet_guidelines.to_s).not_to include("camarón")

        get ai_chat_path
        expect(response).to have_http_status(:ok)

        doc = Nokogiri::HTML(response.body)
        assistant_text = doc.css(".chat-bubble-assistant .chat-bubble-text").last.text
        expect(assistant_text).to include("Martes 15 dic")
        expect(assistant_text).not_to include("He guardado")
        expect(assistant_text).to include(I18n.t("ai_chat_sessions.profile_suggestions.pending_confirmation_notice"))

        assistant_msg = chat_session.ai_chat_messages.where(role: "assistant").last
        suggestion_id = assistant_msg.profile_suggestions.first["id"]

        post accept_profile_suggestion_ai_chat_session_path(chat_session),
             params: { message_id: assistant_msg.id, suggestion_id: suggestion_id }

        expect(response).to redirect_to(ai_chat_path)
        expect(HouseholdSetting.current.diet_guidelines).to include("Alergia: camarón")
      end
    end

    it "strips false save claims in the async JSON response thread_html" do
      travel_to Date.new(2026, 12, 14) do
        fake_client = instance_double(GeminiClient)
        allow(GeminiClient).to receive(:new).and_return(fake_client)
        allow(fake_client).to receive(:generate_intent_response).and_return(
          intent: "ask_today",
          proposal_action: "keep_unchanged",
          reply: "He guardado tu preferencia de preparación en tu perfil.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [],
          new_dishes: [],
          rules: [],
          profile_suggestions: [
            { "kind" => "preparation", "text" => "el pescado solo al horno o frito" }
          ]
        )

        post ai_chat_session_ai_chat_messages_path(chat_session),
             params: { ai_chat_message: { content: "El pescado solo al horno o frito" } },
             headers: { "Accept" => "application/json" }

        expect(response).to have_http_status(:ok)
        json = JSON.parse(response.body)
        expect(json["ok"]).to be(true)
        expect(json["thread_html"]).not_to include("He guardado")
        expect(json["thread_html"]).to include(I18n.t("ai_chat_sessions.profile_suggestions.pending_confirmation_notice"))
        expect(HouseholdSetting.current.diet_guidelines.to_s).not_to include("pescado")
      end
    end

    it "blocks unauthenticated guests from posting chat messages without writing to the database", :unauthenticated do
      expect {
        post ai_chat_session_ai_chat_messages_path(chat_session),
             params: { ai_chat_message: { content: "Somos alérgicos al camarón" } }
      }.not_to change(AiChatMessage, :count)

      expect(response).to redirect_to(new_session_path)
    end

    it "strips dishes containing a saved allergen from AI chat proposals" do
      HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón")

      travel_to Date.new(2026, 12, 14) do
        fake_client = instance_double(GeminiClient)
        allow(GeminiClient).to receive(:new).and_return(fake_client)
        allow(fake_client).to receive(:generate_intent_response).and_return(
          intent: "adjust_partial",
          proposal_action: "create_new",
          reply: "Para el Martes 15 dic propongo Pollo al horno y Pasta con camarones.",
          needs_clarification: false,
          quick_replies: [],
          proposed_changes: [
            { "date" => "2026-12-15", "slot" => "lunch", "dish_id" => chicken_dish.id },
            { "date" => "2026-12-15", "slot" => "dinner", "dish_id" => shrimp_dish.id }
          ],
          new_dishes: [],
          rules: [],
          profile_suggestions: []
        )

        post ai_chat_session_ai_chat_messages_path(chat_session),
             params: { ai_chat_message: { content: "Planifica el martes" } }

        proposal = chat_session.reload.active_proposal
        expect(proposal).to be_present
        expect(proposal.proposed_changes.map { |c| c["dish_id"] }).to eq([ chicken_dish.id ])
        expect(chat_session.ai_chat_messages.last.content).to include("camarón")
      end
    end
  end

  describe "POST /ai_chat_sessions/:id/accept_profile_suggestion" do
    let!(:assistant_message) do
      chat_session.ai_chat_messages.create!(
        role: "assistant",
        content: "¿Guardamos esto en tu perfil?",
        profile_suggestions: [
          {
            "id" => "psug-allergy001",
            "kind" => "allergy",
            "text" => "camarón",
            "formatted_line" => "Alergia: camarón",
            "status" => "pending"
          }
        ]
      )
    end

    it "saves the preference to HouseholdSetting#diet_guidelines and shows it in Settings" do
      post accept_profile_suggestion_ai_chat_session_path(chat_session),
           params: { message_id: assistant_message.id, suggestion_id: "psug-allergy001" }

      expect(response).to redirect_to(ai_chat_path)
      expect(HouseholdSetting.current.diet_guidelines).to include("Alergia: camarón")

      get settings_path(tab: "diet")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Alergia: camarón")
    end

    it "supports JSON response returning updated suggestion card HTML" do
      post accept_profile_suggestion_ai_chat_session_path(chat_session),
           params: { message_id: assistant_message.id, suggestion_id: "psug-allergy001" },
           headers: { "Accept" => "application/json" }

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["ok"]).to be(true)
      expect(json["status"]).to eq("accepted")
      expect(json["card_html"]).to include("Alergia: camarón")
    end

    it "blocks unauthenticated guests without writing to the database", :unauthenticated do
      expect {
        post accept_profile_suggestion_ai_chat_session_path(chat_session),
             params: { message_id: assistant_message.id, suggestion_id: "psug-allergy001" }
      }.not_to change(HouseholdSetting, :count)

      expect(response).to redirect_to(new_session_path)
      expect(assistant_message.reload.profile_suggestions.first["status"]).to eq("pending")
    end

    it "returns 401 JSON for unauthenticated guests without mutating data", :unauthenticated do
      expect {
        post accept_profile_suggestion_ai_chat_session_path(chat_session),
             params: { message_id: assistant_message.id, suggestion_id: "psug-allergy001" },
             headers: { "Accept" => "application/json" }
      }.not_to change(HouseholdSetting, :count)

      expect(response).to have_http_status(:unauthorized)
    end

    it "rejects pantry-mode sessions with unprocessable_content in JSON" do
      pantry_session = AiChatSession.create!(title: "Despensa", mode: "pantry")

      post accept_profile_suggestion_ai_chat_session_path(pantry_session),
           params: { message_id: assistant_message.id, suggestion_id: "psug-allergy001" },
           headers: { "Accept" => "application/json" }

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "POST /ai_chat_sessions/:id/dismiss_profile_suggestion" do
    let!(:assistant_message) do
      chat_session.ai_chat_messages.create!(
        role: "assistant",
        content: "¿Guardamos esto?",
        profile_suggestions: [
          {
            "id" => "psug-dislike01",
            "kind" => "dislike",
            "text" => "pollo con huesos",
            "formatted_line" => "No nos gusta: pollo con huesos",
            "status" => "pending"
          }
        ]
      )
    end

    it "marks the suggestion dismissed without modifying HouseholdSetting" do
      expect {
        post dismiss_profile_suggestion_ai_chat_session_path(chat_session),
             params: { message_id: assistant_message.id, suggestion_id: "psug-dislike01" }
      }.not_to change(HouseholdSetting, :count)

      expect(response).to redirect_to(ai_chat_path)
      expect(assistant_message.reload.profile_suggestions.first["status"]).to eq("dismissed")
    end

    it "blocks unauthenticated guests", :unauthenticated do
      post dismiss_profile_suggestion_ai_chat_session_path(chat_session),
           params: { message_id: assistant_message.id, suggestion_id: "psug-dislike01" }

      expect(response).to redirect_to(new_session_path)
      expect(assistant_message.reload.profile_suggestions.first["status"]).to eq("pending")
    end

    it "returns 401 JSON for unauthenticated guests without mutating data", :unauthenticated do
      post dismiss_profile_suggestion_ai_chat_session_path(chat_session),
           params: { message_id: assistant_message.id, suggestion_id: "psug-dislike01" },
           headers: { "Accept" => "application/json" }

      expect(response).to have_http_status(:unauthorized)
      expect(assistant_message.reload.profile_suggestions.first["status"]).to eq("pending")
    end
  end

  describe "POST /ai_chat_sessions/:id/proposals/:id/apply (allergen defense-in-depth)" do
    it "refuses to apply a proposal slot containing a dish with a saved allergen" do
      HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón")
      proposal = chat_session.ai_chat_proposals.create!(
        status: "active",
        proposed_changes: [
          { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner", "entry_type" => "dish", "dish_id" => shrimp_dish.id, "dish_name" => shrimp_dish.name }
        ],
        proposed_dishes: []
      )

      expect {
        post apply_ai_chat_session_proposal_path(chat_session, proposal),
             params: { change_ids: [ "chg-2026-12-15-dinner" ] }
      }.not_to change(MealPlan, :count)

      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to include("camarón")
      expect(proposal.reload.status).to eq("active")
    end

    it "refuses to apply a proposal containing a proposed new dish with a saved allergen ingredient" do
      HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón")
      proposal = chat_session.ai_chat_proposals.create!(
        status: "active",
        proposed_changes: [
          { "change_id" => "chg-2026-12-16-lunch", "date" => "2026-12-16", "slot" => "lunch", "entry_type" => "dish", "dish_id" => nil, "new_dish_id" => "new_1", "new_dish_name" => "Cazuela especial", "dish_name" => "Cazuela especial" }
        ],
        proposed_dishes: [
          {
            "id" => "new_1",
            "name" => "Cazuela especial",
            "categories" => [ "Lunch" ],
            "ingredients" => [
              { "name" => "Camarones pelados", "supermarket_section" => "Carnicería", "suggested_quantity" => "150g" }
            ]
          }
        ]
      )

      expect {
        post apply_ai_chat_session_proposal_path(chat_session, proposal),
             params: { change_ids: [ "chg-2026-12-16-lunch" ] }
      }.not_to change(Dish, :count)

      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to include("camarón")
      expect(proposal.reload.status).to eq("active")
    end

    it "refuses to apply a proposal referencing an allergen-containing catalog dish by new_dish_name" do
      HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón")
      hidden_shrimp = Dish.create!(name: "Arroz marinero", category: "Lunch")
      DishIngredient.create!(dish: hidden_shrimp, ingredient: shrimp_ing, suggested_quantity: "150g")

      proposal = chat_session.ai_chat_proposals.create!(
        status: "active",
        proposed_changes: [
          { "change_id" => "chg-2026-12-16-dinner", "date" => "2026-12-16", "slot" => "dinner", "entry_type" => "dish", "dish_id" => nil, "new_dish_name" => "Arroz marinero", "dish_name" => "Arroz marinero" }
        ],
        proposed_dishes: []
      )

      expect {
        post apply_ai_chat_session_proposal_path(chat_session, proposal),
             params: { change_ids: [ "chg-2026-12-16-dinner" ] }
      }.not_to change(MealPlan, :count)

      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to include("camarón")
      expect(proposal.reload.status).to eq("active")
    end
  end

  describe "POST /ai_chat_sessions/:id/apply (allergen defense-in-depth on legacy apply)" do
    it "refuses to apply a session plan containing a saved allergen" do
      HouseholdSetting.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón")
      chat_session.update!(
        phase: "proposed",
        proposed_changes: [
          { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner", "entry_type" => "dish", "dish_id" => shrimp_dish.id, "dish_name" => shrimp_dish.name }
        ]
      )

      expect {
        post apply_ai_chat_session_path(chat_session)
      }.not_to change(MealPlan, :count)

      expect(response).to redirect_to(ai_chat_path)
      expect(flash[:alert]).to be_present
    end
  end
end
