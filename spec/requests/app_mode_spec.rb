require "rails_helper"

RSpec.describe "Android TWA App Mode, Bottom Nav, Manifest Shortcuts & Settings Logout", type: :request do
  describe "Browser (Web) mode by default" do
    it "renders the top navbar and omits the App Mode bottom navigation" do
      get root_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('class="app-nav"')
      expect(response.body).not_to include('class="app-bottom-nav"')
      expect(response.body).not_to include('class="app-mode"')
    end
  end

  describe "Entering, persisting, and exiting App Mode (authenticated owner)" do
    it "activates App Mode via ?source=app, hides top nav, renders 4-tab bottom nav, and persists across navigations" do
      get root_path(source: "app")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('<body class="app-mode">')
      expect(response.body).not_to include('class="app-nav"')
      expect(response.body).to include('class="app-bottom-nav"')

      expect(response.body).to include(I18n.t("layout.app_nav.calendar"))
      expect(response.body).to include(I18n.t("layout.app_nav.shopping_list"))
      expect(response.body).to include(I18n.t("layout.app_nav.ai_chat"))
      expect(response.body).to include(I18n.t("layout.app_nav.settings"))
      expect(response.body).to include("<svg")

      # Persists via dm_app_mode cookie on subsequent pages without ?source=app
      get shopping_list_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('<body class="app-mode">')
      expect(response.body).to include('class="app-bottom-nav"')
      expect(response.body).to include('aria-current="page"')

      get settings_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('<body class="app-mode">')
      expect(response.body).to include(I18n.t("settings.show.logout"))
    end

    it "activates App Mode when launched from an android-app:// referrer" do
      get root_path, headers: { "HTTP_REFERER" => "android-app://com.dixongarcia.dailymeals" }
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('<body class="app-mode">')
      expect(response.body).to include('class="app-bottom-nav"')
    end

    it "exits App Mode and restores the top navbar when ?source=web is passed" do
      get root_path(source: "app")
      expect(response.body).to include('class="app-bottom-nav"')

      get root_path(source: "web")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('class="app-nav"')
      expect(response.body).not_to include('class="app-bottom-nav"')

      # Stays in Web Mode on subsequent requests
      get shopping_list_path
      expect(response.body).to include('class="app-nav"')
      expect(response.body).not_to include('class="app-bottom-nav"')
    end

    it "refreshes the dm_app_mode cookie on cold TWA re-launches (?source=app) so App Mode never expires mid-use" do
      get root_path(source: "app")
      expect(Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("dm_app_mode=1") }).to be_present

      # Regular internal navigation does not re-emit dm_app_mode
      get shopping_list_path
      expect(Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("dm_app_mode=") }).to be_nil

      # Cold TWA launch refreshes the 365-day TTL
      get root_path(source: "app")
      refreshed = Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("dm_app_mode=1") }
      expect(refreshed).to be_present
    end
  end

  describe "Guest read-only App Mode", unauthenticated: true do
    it "renders 3 guest tabs (Calendario, Compras, Entrar), omits owner tabs, and writes zero DB records" do
      expect {
        get root_path(source: "app")
      }.not_to change { [ HouseholdSetting.count, AiChatSession.count ] }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('<body class="app-mode">')
      expect(response.body).to include('class="app-bottom-nav"')
      expect(response.body).to include(I18n.t("layout.app_nav.calendar"))
      expect(response.body).to include(I18n.t("layout.app_nav.shopping_list"))
      expect(response.body).to include(I18n.t("layout.app_nav.login"))
      expect(response.body).not_to include(I18n.t("layout.app_nav.ai_chat"))
      expect(response.body).not_to include(I18n.t("layout.app_nav.settings"))
    end
  end

  describe "PWA manifest start_url, Android shortcuts & Service Worker", unauthenticated: true do
    it "serves start_url /?source=app and the 3 Android shortcuts in manifest.json" do
      get pwa_manifest_path(format: :json)
      expect(response).to have_http_status(:ok)

      manifest = JSON.parse(response.body)
      expect(manifest["start_url"]).to eq("/?source=app")
      expect(manifest["shortcuts"].map { |s| s["url"] }).to eq([
        "/ai_chat?source=app",
        "/ai_chat?mode=pantry&source=app",
        "/shopping_list?source=app"
      ])
    end

    it "bumps Service Worker cache to dailymeals-v8 and bypasses /.well-known/" do
      get pwa_service_worker_path(format: :js)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("dailymeals-v8")
      expect(response.body).to include('url.pathname.startsWith("/.well-known/")')
    end
  end
end
