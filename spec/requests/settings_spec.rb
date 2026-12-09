require "rails_helper"

RSpec.describe "Settings & Integrations", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  describe "Navigation consolidation" do
    it "shows exactly 4 owner navbar links (Calendario, Compras, Chat IA, Configuración) and moves Platos into Settings" do
      get root_path
      expect(response).to have_http_status(:success)

      doc = Nokogiri::HTML(response.body)
      nav_links = doc.css("nav.app-nav a.nav-link").map { |el| el.text.strip }
      expect(nav_links).to eq([
        I18n.t("layout.calendar"),
        I18n.t("layout.shopping_list"),
        I18n.t("layout.ai_chat"),
        I18n.t("layout.settings")
      ])
      expect(response.body).not_to include("🔑 API Keys")
      expect(response.body).not_to include(I18n.t("layout.ingredients"))

      get dishes_path
      expect(response).to have_http_status(:success)
      expect(response.body).to include(I18n.t("dishes.index.ingredients_button"))
    end
  end

  describe "GET /settings" do
    it "renders the Diet & Household tab by default and omits the removed History tab" do
      get settings_path
      expect(response).to have_http_status(:success)
      expect(response.body).to include(I18n.t("settings.show.title"))
      expect(response.body).to include(I18n.t("settings.diet.title"))
      expect(response.body).to include(I18n.t("settings.show.tabs.pantry"))
      expect(response.body).to include(I18n.t("settings.show.tabs.dishes"))
      expect(response.body).not_to include(I18n.t("settings.show.tabs.history"))
    end

    it "renders the Pantry index tab grouped by market section with metrics, 1-tap controls, and collapsed out-of-stock staples" do
      travel_to Time.zone.local(2026, 12, 7, 10, 0, 0) do
        Ingredient.create!(
          name: "Plátano maduro", supermarket_section: "Verdulería",
          pantry_staple: false, stock_status: "in_stock",
          stock_quantity: "4 unidades", stock_updated_at: 8.days.ago
        )
        Ingredient.create!(
          name: "Pechuga de pollo", supermarket_section: "Carnicería",
          pantry_staple: false, stock_status: "in_stock",
          stock_quantity: "1 kg", stock_updated_at: 1.day.ago
        )
        Ingredient.create!(
          name: "Aceite de oliva", supermarket_section: "Despensa",
          pantry_staple: true, stock_status: "low",
          stock_updated_at: 10.days.ago
        )
        Ingredient.create!(
          name: "Harina PAN", supermarket_section: "Víveres",
          pantry_staple: true, stock_status: "out_of_stock"
        )
        Ingredient.create!(
          name: "Cilantro agotado", supermarket_section: "Verdulería",
          pantry_staple: false, stock_status: "out_of_stock"
        )

        get settings_path(tab: "pantry")
        expect(response).to have_http_status(:success)

        doc = Nokogiri::HTML(response.body)
        expect(doc.at_css("#settings-pantry-panel")).to be_present
        expect(response.body).to include(I18n.t("settings.pantry.title"))
        expect(response.body).to include("Plátano maduro")
        expect(response.body).to include("4 unidades")
        expect(response.body).to include("Pechuga de pollo")
        expect(response.body).to include("1 kg")
        expect(response.body).to include("Aceite de oliva")
        expect(response.body).to include(I18n.t("ai_chat_sessions.pantry.stale_badge", days: 8))
        expect(response.body).to include(I18n.t("ai_chat_sessions.pantry.clear_stale_button", count: 1))
        expect(response.body).to include("Harina PAN")
        expect(doc.at_css("#settings-pantry-sections").text).not_to include("Cilantro agotado")

        expect(doc.at_css("#pantry-quick-add-open-btn")).to be_present
        modal = doc.at_css("#pantry-quick-add-modal")
        expect(modal).to be_present
        expect(modal["data-default-mode"]).to eq("existing")
        expect(doc.at_css("section.card #pantry-quick-add-modal")).to be_nil
        expect(doc.at_css(".settings-container > #pantry-quick-add-modal")).to be_present
        expect(modal.at_css("optgroup[label='#{I18n.t("settings.pantry.quick_add.group_out_of_stock")}']").text).to include("Cilantro agotado")
        expect(modal.at_css("optgroup[label='#{I18n.t("settings.pantry.quick_add.group_in_pantry")}']").text).to include("Pechuga de pollo")

        fresh_rows = doc.css("#settings-pantry-sections .pantry-inventory-row[data-pantry-staple='false']")
        staple_rows = doc.css("#settings-pantry-sections .pantry-inventory-row[data-pantry-staple='true']")
        expect(fresh_rows.size).to eq(2)
        expect(fresh_rows.all? { |row| row.at_css(".pantry-qty-pill").present? }).to be(true)
        expect(staple_rows.size).to eq(1)
        expect(staple_rows.first.at_css(".pantry-qty-pill")).to be_nil

        section_headers = doc.css(".pantry-section-group .pantry-section-header").map(&:text)
        expect(section_headers.map { |text| text.include?("Verdulería") }.index(true)).to be < section_headers.map { |text| text.include?("Carnicería") }.index(true)
        expect(section_headers.map { |text| text.include?("Carnicería") }.index(true)).to be < section_headers.map { |text| text.include?("Despensa") }.index(true)

        staples_details = doc.at_css("details.pantry-staples-details")
        expect(staples_details).to be_present
        expect(staples_details["open"]).to be_nil
        expect(staples_details.text).to include(I18n.t("settings.pantry.out_of_stock_staples_title"))
        expect(staples_details.text).to include("Harina PAN")

        expect(doc.at_css('[data-metric-count="in_stock"]').text.strip).to eq("2")
        expect(doc.at_css('[data-metric-count="low"]').text.strip).to eq("1")
        expect(doc.at_css('[data-metric-count="stale"]').text.strip).to eq("1")
        expect(doc.css(".pantry-metric-card[disabled]")).to be_empty

        clear_stale_form = doc.at_css("form[action='#{pantry_clear_stale_path}']")
        expect(clear_stale_form).to be_present
        expect(clear_stale_form.at_css("input[name='return_to'][value='settings']")).to be_present
        expect(clear_stale_form.at_css("button.btn-pantry-clear-stale")["data-confirm-template"]).to include("__COUNT__")
      end
    end

    it "renders a clear Spanish empty state when tab=pantry has no active inventory items" do
      Ingredient.create!(
        name: "Arroz blanco", supermarket_section: "Víveres",
        pantry_staple: true, stock_status: "out_of_stock"
      )

      get settings_path(tab: "pantry")
      expect(response).to have_http_status(:success)
      doc = Nokogiri::HTML(response.body)
      expect(response.body).to include(I18n.t("settings.pantry.empty_title"))
      expect(response.body).to include(I18n.t("settings.pantry.empty_subtitle"))
      expect(response.body).to include(ai_chat_path(mode: "pantry"))
      expect(response.body).to include(ingredients_path)
      expect(response.body).to include("Arroz blanco")
      expect(doc.css(".pantry-metric-card[disabled]").size).to eq(3)
    end

    it "omits the out-of-stock staples block when there are no pantry ingredients at all" do
      get settings_path(tab: "pantry")
      expect(response).to have_http_status(:success)

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css(".settings-pantry-empty")).to be_present
      expect(doc.at_css("details.pantry-staples-details")).to be_nil
      expect(doc.css(".pantry-metric-card[disabled]").size).to eq(3)
      expect(doc.at_css("#pantry-entry-mode")["value"]).to eq("new")
      expect(doc.at_css("#pantry-quick-add-modal")["data-default-mode"]).to eq("new")
      expect(doc.at_css("section.card #pantry-quick-add-modal")).to be_nil
      expect(doc.at_css("[data-entry-mode='existing']")["disabled"]).not_to be_nil
    end

    it "renders the Dishes catalog tab with Ingredientes and Add New Dish actions when tab=dishes" do
      Dish.create!(name: "Pabellón criollo", categories: [ "Lunch" ])

      get settings_path(tab: "dishes")
      expect(response).to have_http_status(:success)
      expect(response.body).to include("Pabellón criollo")
      expect(response.body).to include(I18n.t("dishes.index.add_new"))
      expect(response.body).to include(I18n.t("dishes.index.ingredients_button"))
    end

    it "renders the Integrations tab with API Key manager and Variant 1 Pantry Webhook quick-setup card" do
      get settings_path(tab: "integrations")
      expect(response).to have_http_status(:success)
      expect(response.body).to include(I18n.t("settings.show.integrations_intro"))
      expect(response.body).to include(I18n.t("api_keys.index.keys_title"))

      doc = Nokogiri::HTML(response.body)
      card = doc.at_css("#pantry-webhook-setup-card")
      expect(card).to be_present
      expect(card.text).to include(I18n.t("settings.integrations.webhook_title"))
      expect(card.at_css("#pantry-webhook-url").text.strip).to end_with("/api/v1/pantry")
      expect(card.css("[data-webhook-tab]").map { |el| el["data-webhook-tab"] }).to eq(%w[tasker home_assistant curl])
      expect(card.css("[data-webhook-mode]").map { |el| el["data-webhook-mode"] }).to eq(%w[apply queue])
      expect(card.at_css(".webhook-key-warning")).to be_present

      ApiKey.create!(name: "MacroDroid")
      get settings_path(tab: "integrations")
      doc_with_key = Nokogiri::HTML(response.body)
      expect(doc_with_key.at_css("#pantry-webhook-setup-card .webhook-key-warning")).to be_nil
      expect(doc_with_key.at_css("#pantry-webhook-setup-card .webhook-key-ready")).to be_present
    end

    it "redirects unauthenticated guests from /settings?tab=integrations to login", :unauthenticated do
      get settings_path(tab: "integrations")
      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "Integrations form redirect from Settings" do
    it "redirects back to /settings?tab=integrations when return_to=settings is sent" do
      post api_keys_path, params: { return_to: "settings", api_key: { name: "iPhone Atajos" } }
      expect(response).to redirect_to(settings_path(tab: "integrations"))
      expect(flash[:plain_token]).to start_with("dmeal_live_")

      key = ApiKey.last
      patch api_key_path(key), params: { return_to: "settings", api_key: { active: false } }
      expect(response).to redirect_to(settings_path(tab: "integrations"))

      delete api_key_path(key), params: { return_to: "settings" }
      expect(response).to redirect_to(settings_path(tab: "integrations"))
    end
  end
end
