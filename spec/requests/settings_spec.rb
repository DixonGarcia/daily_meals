require "rails_helper"

RSpec.describe "Settings & Integrations", type: :request do
  describe "Navigation consolidation" do
    it "replaces API Keys navbar item with Configuración and moves Ingredientes to the dishes catalog" do
      get root_path
      expect(response).to have_http_status(:success)
      expect(response.body).to include(I18n.t("layout.settings"))
      expect(response.body).to include(I18n.t("layout.shopping_list"))
      expect(response.body).not_to include("🔑 API Keys")
      expect(response.body).not_to include(I18n.t("layout.ingredients"))

      nav_links = response.body.scan(/<a [^>]*class="nav-link[^"]*"/).size
      expect(nav_links).to eq(4)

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
      expect(response.body).not_to include(I18n.t("settings.show.tabs.history"))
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
