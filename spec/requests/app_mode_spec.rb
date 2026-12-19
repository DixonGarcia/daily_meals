require "rails_helper"

RSpec.describe "FEAT-33 App Mode: Bottom Navigation, start_url & Shortcuts", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  describe "App Mode detection and cookie lifecycle" do
    it "keeps normal browser visits out of App Mode without setting the app_mode cookie" do
      get root_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("body")["class"].to_s.split).not_to include("app-mode")
      expect(response.cookies["app_mode"]).to be_nil
      expect(doc.at_css("nav.app-nav")).to be_present
    end

    it "activates App Mode on /?source=app, defaults to Caracas Day View, and persists across navigations" do
      dish = Dish.create!(name: "Pollo guisado con arroz", categories: [ "Lunch" ])
      MealPlan.create!(date: Date.new(2026, 11, 18), lunch_dish: dish)

      # 2026-11-19 02:00 UTC is Wednesday 2026-11-18 22:00 in Caracas (UTC-4)
      travel_to Time.utc(2026, 11, 19, 2, 0, 0) do
        get root_path(source: "app")
        expect(response).to have_http_status(:ok)
        expect(response.cookies["app_mode"]).to eq("1")

        doc = Nokogiri::HTML(response.body)
        expect(doc.at_css("body")["class"].to_s.split).to include("app-mode")
        viewport_content = doc.at_css('meta[name="viewport"]')["content"]
        expect(viewport_content).to include("viewport-fit=cover")
        expect(viewport_content).to include("interactive-widget=resizes-content")
        expect(response.body).to include("Miércoles")
        expect(response.body).to include("Pollo guisado con arroz")

        # Persists on subsequent visits without ?source=app
        get shopping_list_path
        expect(response).to have_http_status(:ok)
        shopping_doc = Nokogiri::HTML(response.body)
        expect(shopping_doc.at_css("body")["class"].to_s.split).to include("app-mode")
      end
    end

    it "activates App Mode when launched from an Android TWA referrer" do
      get root_path, headers: { "HTTP_REFERER" => "android-app://com.dixongarcia.dailymeals" }
      expect(response).to have_http_status(:ok)
      expect(response.cookies["app_mode"]).to eq("1")

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("body")["class"].to_s.split).to include("app-mode")
    end

    it "exits App Mode and clears the app_mode cookie on ?source=web" do
      get root_path(source: "app")
      expect(response.cookies["app_mode"]).to eq("1")

      get root_path(source: "web")
      expect(response).to have_http_status(:ok)
      expect(response.cookies["app_mode"]).to be_nil

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("body")["class"].to_s.split).not_to include("app-mode")
    end
  end

  describe "Owner bottom navigation bar (Variant 1)" do
    it "renders 3 primary tabs plus a compact settings gear with active aria-current states and zero emojis" do
      get root_path(source: "app")
      doc = Nokogiri::HTML(response.body)

      nav = doc.at_css("nav.app-bottom-nav")
      expect(nav).to be_present
      expect(nav["aria-label"]).to eq(I18n.t("layout.app_nav.aria_label"))

      links = nav.css("a.app-bottom-nav-item")
      expect(links.size).to eq(4)
      expect(links.map { |a| a["href"] }).to eq([
        root_path,
        shopping_list_path,
        ai_chat_path,
        settings_path
      ])

      expect(links[0]["class"].split).to include("active")
      expect(links[0]["aria-current"]).to eq("page")
      expect(links[1..3].map { |a| a["aria-current"] }).to all(be_nil)

      gear_link = links[3]
      expect(gear_link["class"].split).to include("app-bottom-nav-item-settings")
      expect(gear_link["aria-label"]).to eq(I18n.t("layout.app_nav.settings"))
      expect(nav.css("svg.app-bottom-nav-icon").size).to eq(4)
      expect(nav.text).not_to match(/[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}]/)
    end

    it "marks Compras active on /shopping_list" do
      get root_path(source: "app")
      get shopping_list_path
      doc = Nokogiri::HTML(response.body)

      active_links = doc.css('nav.app-bottom-nav a.app-bottom-nav-item[aria-current="page"]')
      expect(active_links.size).to eq(1)
      expect(active_links.first["href"]).to eq(shopping_list_path)
    end

    it "marks Chat IA active on /ai_chat and renders full-height chat container" do
      get root_path(source: "app")
      get ai_chat_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("body")["class"].to_s.split).to include("app-mode")
      expect(doc.at_css("main.main-content-chat")).to be_present

      active_links = doc.css('nav.app-bottom-nav a.app-bottom-nav-item[aria-current="page"]')
      expect(active_links.size).to eq(1)
      expect(active_links.first["href"]).to eq(ai_chat_path)
    end

    it "marks Settings gear active on /settings and provides a logout button" do
      get root_path(source: "app")
      get settings_path
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      active_links = doc.css('nav.app-bottom-nav a.app-bottom-nav-item[aria-current="page"]')
      expect(active_links.size).to eq(1)
      expect(active_links.first["href"]).to eq(settings_path)

      logout_btn = doc.at_css(".settings-logout-btn")
      expect(logout_btn).to be_present
      expect(logout_btn.text.strip).to eq(I18n.t("layout.app_nav.logout"))
      expect(logout_btn.text).not_to match(/[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}]/)
      logout_form = logout_btn.ancestors("form").first
      expect(logout_form["class"].to_s.split).to include("settings-logout-form")
      expect(logout_form["action"]).to eq(session_path)
    end

    it "preserves App Mode when signing out from /settings and marks Entrar active on /session/new" do
      get root_path(source: "app")
      delete session_path
      expect(response).to redirect_to(new_session_path)

      follow_redirect!
      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("body")["class"].to_s.split).to include("app-mode")
      active_links = doc.css('nav.app-bottom-nav a.app-bottom-nav-item[aria-current="page"]')
      expect(active_links.size).to eq(1)
      expect(active_links.first["href"]).to eq(new_session_path)
    end
  end

  describe "Guest read-only isolation in App Mode", unauthenticated: true do
    it "renders read-only bottom nav (Calendario, Compras, Entrar) with zero DB writes" do
      expect {
        get root_path(source: "app")
      }.not_to change { [ AiChatSession.count, HouseholdSetting.count ] }

      expect(response).to have_http_status(:ok)
      expect(response.cookies["app_mode"]).to eq("1")

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("body")["class"].to_s.split).to include("app-mode")

      links = doc.css("nav.app-bottom-nav a.app-bottom-nav-item")
      expect(links.map { |a| a["href"] }).to eq([
        root_path,
        shopping_list_path,
        new_session_path
      ])
      expect(doc.at_css("nav.app-bottom-nav a[href='#{ai_chat_path}']")).to be_nil
      expect(doc.at_css("nav.app-bottom-nav a[href='#{settings_path}']")).to be_nil
    end

    it "does not set app_mode cookie on normal guest browser visits" do
      get root_path
      expect(response).to have_http_status(:ok)
      expect(response.cookies["app_mode"]).to be_nil

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css("body")["class"].to_s.split).not_to include("app-mode")
    end

    it "still redirects guests from /ai_chat and /settings to login when app_mode=1 is set" do
      get root_path(source: "app")

      expect {
        get ai_chat_path
      }.not_to change(AiChatSession, :count)
      expect(response).to redirect_to(new_session_path)

      expect {
        get settings_path
      }.not_to change(HouseholdSetting, :count)
      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "PWA manifest and service worker", unauthenticated: true do
    it "serves stable id, start_url /?source=app, and 3 ordered shortcuts in manifest.json" do
      get pwa_manifest_path(format: :json)
      expect(response).to have_http_status(:ok)

      manifest = JSON.parse(response.body)
      expect(manifest["id"]).to eq("/")
      expect(manifest["start_url"]).to eq("/?source=app")
      expect(manifest["display"]).to eq("standalone")

      shortcuts = manifest["shortcuts"]
      expect(shortcuts.size).to eq(3)
      expect(shortcuts.map { |s| s["url"] }).to eq([
        "/ai_chat",
        "/ai_chat?mode=pantry",
        "/shopping_list"
      ])
      expect(shortcuts.map { |s| s["name"] }).to eq([
        "Chat IA",
        "Despensa (voz)",
        "Compras"
      ])
      expect(shortcuts.all? { |s| s["icons"].is_a?(Array) && s["icons"].any? }).to be(true)
    end

    it "bumps service worker CACHE_NAME to dailymeals-v8 and never precaches /?source=app" do
      get pwa_service_worker_path(format: :js)
      expect(response).to have_http_status(:ok)

      expect(response.body).to include('const CACHE_NAME = "dailymeals-v8"')
      expect(response.body).not_to include("/?source=app")
      expect(response.body).to include('url.searchParams.has("source")')
      expect(response.body).to include("caches.match(url.pathname)")
    end
  end
end
