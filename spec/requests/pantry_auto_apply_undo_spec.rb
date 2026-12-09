require "rails_helper"

RSpec.describe "Pantry Chat Auto-Apply & 1-Tap Undo (Variant 1)", type: :request do
  include ActiveSupport::Testing::TimeHelpers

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
      stock_status: "low",
      stock_quantity: "2 unidades",
      stock_updated_at: Time.zone.local(2026, 12, 2, 10, 0, 0)
    )
  end
  let!(:pantry_session) { AiChatSession.create!(title: "Despensa", mode: "pantry") }

  describe "Guest access protection", :unauthenticated do
    it "redirects unauthenticated requests away from undo_pantry and settings/pantry without mutating DB" do
      expect {
        post undo_pantry_ai_chat_session_path(pantry_session), params: { message_id: 1 }
      }.not_to change(HouseholdSetting, :count)
      expect(response).to redirect_to(new_session_path)

      expect {
        patch update_pantry_settings_path, params: { household_setting: { pantry_auto_apply_enabled: "0" } }
      }.not_to change(HouseholdSetting, :count)
      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "PATCH /settings/pantry" do
    it "toggles HouseholdSetting#pantry_auto_apply_enabled and redirects back to settings or pantry chat" do
      patch update_pantry_settings_path,
            params: { household_setting: { pantry_auto_apply_enabled: "0" } }

      expect(response).to redirect_to(settings_path(tab: "pantry"))
      expect(HouseholdSetting.current.reload.pantry_auto_apply_enabled?).to be(false)
      expect(flash[:notice]).to eq(I18n.t("settings.pantry.auto_apply.paused_notice"))

      patch update_pantry_settings_path,
            params: { return_to: "pantry_chat", household_setting: { pantry_auto_apply_enabled: "1" } }

      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(HouseholdSetting.current.reload.pantry_auto_apply_enabled?).to be(true)
      expect(flash[:notice]).to eq(I18n.t("settings.pantry.auto_apply.enabled_notice"))
    end

    it "ignores unsafe return_to values and returns unprocessable_content on blank boolean" do
      patch update_pantry_settings_path,
            params: { return_to: "https://evil.example/phish", household_setting: { pantry_auto_apply_enabled: "0" } }
      expect(response).to redirect_to(settings_path(tab: "pantry"))

      patch update_pantry_settings_path,
            params: { household_setting: { pantry_auto_apply_enabled: "" } }
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "GET /ai_chat?mode=pantry and POST /ai_chat_sessions/:id/undo_pantry" do
    it "renders Variant 1 inline auto-applied card with Before -> After transitions and 1-tap Deshacer button" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).with(profile: :lite).and_return(fake_client)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Actualicé tu pollo automáticamente; confirma el aguacate nuevo.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          },
          {
            "item_type" => "ingredient",
            "ingredient_id" => nil,
            "name" => "Aguacate criollo",
            "supermarket_section" => "Verdulería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "2 unidades",
            "confidence" => "high"
          }
        ]
      })

      post ai_chat_session_ai_chat_messages_path(pantry_session),
           params: { ai_chat_message: { content: "Compré 1 kg de pollo y 2 aguacates" } }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(chicken.reload.stock_status).to eq("in_stock")
      expect(chicken.stock_quantity).to eq("1 kg")

      get ai_chat_path(mode: "pantry")
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css(".pantry-auto-apply-pill")).to be_present
      expect(response.body).to include(I18n.t("ai_chat_sessions.pantry.auto_apply_active_pill"))

      inline_card = doc.at_css(".pantry-auto-applied-card")
      expect(inline_card).to be_present
      expect(inline_card.text).to include("Pechuga de pollo")
      expect(inline_card.text).to include("1 kg")
      expect(inline_card.at_css(".btn-pantry-undo")).to be_present

      # Brand-new ingredient stays in confirmation card
      confirm_card = doc.at_css("#pantry-confirm-card")
      expect(confirm_card).to be_present
      expect(confirm_card.text).to include("Aguacate criollo")
      expect(confirm_card.text).not_to include("Pechuga de pollo")

      assistant_message = pantry_session.ai_chat_messages.where(role: "assistant").last
      post undo_pantry_ai_chat_session_path(pantry_session), params: { message_id: assistant_message.id }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(flash[:notice]).to eq(I18n.t("ai_chat_sessions.pantry.undo_notice", count: 1))

      expect(chicken.reload.stock_status).to eq("out_of_stock")
      expect(chicken.stock_quantity).to be_nil
      expect(chicken.stock_updated_at).to be_nil

      get ai_chat_path(mode: "pantry")
      undone_doc = Nokogiri::HTML(response.body)
      expect(undone_doc.at_css(".pantry-auto-applied-card.is-undone")).to be_present
      expect(undone_doc.at_css(".btn-pantry-undo")).to be_nil
    end

    it "renders conflict state (not partial undo) when all auto-applied items were manually edited" do
      fake_client = instance_double(GeminiClient)
      allow(GeminiClient).to receive(:new).with(profile: :lite).and_return(fake_client)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Actualicé tu pollo.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          }
        ]
      })

      post ai_chat_session_ai_chat_messages_path(pantry_session),
           params: { ai_chat_message: { content: "Compré 1 kg de pollo" } }

      travel 5.minutes do
        chicken.update_stock!(status: "low", quantity: "300 g")
      end

      assistant_message = pantry_session.ai_chat_messages.where(role: "assistant").last
      post undo_pantry_ai_chat_session_path(pantry_session), params: { message_id: assistant_message.id }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.pantry.undo_conflict_alert", skipped: "Pechuga de pollo"))

      get ai_chat_path(mode: "pantry")
      doc = Nokogiri::HTML(response.body)
      card = doc.at_css(".pantry-auto-applied-card.is-undone")
      expect(card).to be_present
      expect(card.text).to include(I18n.t("ai_chat_sessions.pantry.undone_conflict_title"))
      expect(card.text).to include(I18n.t("ai_chat_sessions.pantry.undone_conflict_badge"))
      expect(card.text).not_to include(I18n.t("ai_chat_sessions.pantry.undone_partial_title"))
    end

    it "rejects undo_pantry on a menu-mode session" do
      menu_session = AiChatSession.create!(title: "Menú", mode: "menu")
      post undo_pantry_ai_chat_session_path(menu_session), params: { message_id: 1 }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry"))
      expect(flash[:alert]).to eq(I18n.t("ai_chat_sessions.controller.invalid_mode"))
    end
  end

  describe "GET /settings?tab=pantry" do
    it "renders the auto-apply toggle control in the Settings Pantry tab" do
      get settings_path(tab: "pantry")
      expect(response).to have_http_status(:ok)
      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("form[action='#{update_pantry_settings_path}']")).to be_present
      expect(response.body).to include(I18n.t("settings.pantry.auto_apply.title"))
    end
  end
end
