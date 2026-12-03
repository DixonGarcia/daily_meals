require "rails_helper"

RSpec.describe "Settings & Integrations", type: :request do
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
      expect(response.body).to include(I18n.t("settings.show.tabs.dishes"))
      expect(response.body).not_to include(I18n.t("settings.show.tabs.history"))
    end

    it "renders the Dishes catalog tab with Ingredientes and Add New Dish actions when tab=dishes" do
      Dish.create!(name: "Pabellón criollo", categories: [ "Lunch" ])

      get settings_path(tab: "dishes")
      expect(response).to have_http_status(:success)
      expect(response.body).to include("Pabellón criollo")
      expect(response.body).to include(I18n.t("dishes.index.add_new"))
      expect(response.body).to include(I18n.t("dishes.index.ingredients_button"))
    end

    it "renders the Integrations tab with API Key manager when tab=integrations" do
      get settings_path(tab: "integrations")
      expect(response).to have_http_status(:success)
      expect(response.body).to include(I18n.t("settings.show.integrations_intro"))
      expect(response.body).to include(I18n.t("api_keys.index.keys_title"))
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
