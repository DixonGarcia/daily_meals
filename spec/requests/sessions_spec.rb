require 'rails_helper'

RSpec.describe "Sessions & Single-Owner Access Control", type: :request, unauthenticated: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:master_password) { "super-secret-owner-key-2026" }

  def set_cookie_headers
    Array(response.headers["Set-Cookie"]).flat_map { |header| header.to_s.split("\n") }
  end

  def owner_session_set_cookie_header
    set_cookie_headers.find { |header| header.start_with?("owner_session=") }
  end

  def build_encrypted_cookie_value(raw_value)
    request_env = Rails.application.env_config.dup
    jar = ActionDispatch::Cookies::CookieJar.build(ActionDispatch::Request.new(request_env), {})
    jar.encrypted[:owner_session] = raw_value
    CGI.escape(jar[:owner_session])
  end

  around do |example|
    original_password = ENV["APP_ACCESS_PASSWORD"]
    ENV["APP_ACCESS_PASSWORD"] = master_password
    example.run
  ensure
    ENV["APP_ACCESS_PASSWORD"] = original_password
  end

  describe "Unauthenticated access protection" do
    it "allows public read-only access to GET / and GET /dishes" do
      get root_path
      expect(response).to have_http_status(:ok)

      get dishes_path
      expect(response).to have_http_status(:ok)
    end

    it "redirects GET /dishes/new to the login page with an alert" do
      get new_dish_path
      expect(response).to redirect_to(new_session_path)
      expect(flash[:alert]).to eq(I18n.t("sessions.controller.unauthenticated"))
    end

    it "redirects GET /ingredients to the login page" do
      get ingredients_path
      expect(response).to redirect_to(new_session_path)
    end

    it "redirects GET /api_keys to the login page" do
      get api_keys_path
      expect(response).to redirect_to(new_session_path)
    end

    it "blocks unauthenticated mutations on PATCH /meal_plans/update_day" do
      patch update_day_meal_plans_path, params: { date: PlanningWeek.current.start_date.iso8601, lunch_dish_id: nil, dinner_dish_id: nil }
      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "GET /session/new" do
    it "renders the login page successfully" do
      get new_session_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("sessions.new.title"))
      expect(response.body).to include(I18n.t("sessions.new.submit"))
    end
  end

  describe "POST /session" do
    context "with valid master password" do
      it "creates an encrypted session cookie and redirects to root" do
        post session_path, params: { password: master_password }
        expect(response).to redirect_to(root_path)
        expect(flash[:notice]).to eq(I18n.t("sessions.controller.signed_in"))

        follow_redirect!
        expect(response).to have_http_status(:ok)
        expect(response.body).to include(I18n.t("layout.logout"))
      end
    end

    context "with invalid password" do
      it "rejects login with 422 Unprocessable Content and shows alert" do
        post session_path, params: { password: "wrong-password" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include(I18n.t("sessions.controller.invalid_password"))

        get settings_path
        expect(response).to redirect_to(new_session_path)
      end
    end

    context "when ENV['APP_ACCESS_PASSWORD'] is blank (fail-closed guard)" do
      it "denies login even if an empty or non-empty password is submitted" do
        ENV["APP_ACCESS_PASSWORD"] = ""
        post session_path, params: { password: "" }
        expect(response).to have_http_status(:unprocessable_content)

        post session_path, params: { password: "any-password" }
        expect(response).to have_http_status(:unprocessable_content)

        get settings_path
        expect(response).to redirect_to(new_session_path)
      end
    end
  end

  describe "Session revocation & logout" do
    it "logs out via DELETE /session and prevents subsequent access" do
      post session_path, params: { password: master_password }
      expect(response).to redirect_to(root_path)

      delete session_path
      expect(response).to redirect_to(new_session_path)
      expect(flash[:notice]).to eq(I18n.t("sessions.controller.signed_out"))

      get settings_path
      expect(response).to redirect_to(new_session_path)
    end

    it "immediately invalidates existing session cookies if ENV['APP_ACCESS_PASSWORD'] is rotated" do
      post session_path, params: { password: master_password }
      get settings_path
      expect(response).to have_http_status(:ok)

      ENV["APP_ACCESS_PASSWORD"] = "rotated-new-password-999"
      get settings_path
      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "Rolling ~1-year owner session" do
    let(:login_time) { Time.utc(2026, 12, 19, 12, 0, 0) }

    it "issues an HttpOnly SameSite=Lax cookie expiring in ~365 days on login, with Secure over HTTPS" do
      travel_to(login_time) do
        post session_path, params: { password: master_password }, headers: { "X-Forwarded-Proto" => "https" }
        expect(response).to redirect_to(root_path)

        header = owner_session_set_cookie_header
        expect(header).to be_present
        expect(header).to match(/httponly/i)
        expect(header).to match(/samesite=lax/i)
        expect(header).to match(/secure/i)

        expires_match = header.match(/expires=([^;]+)/i)
        expect(expires_match).to be_present
        expires_at = Time.httpdate(expires_match[1])
        expect(expires_at).to be_within(5.seconds).of(login_time + 365.days)
      end
    end

    it "does not rewrite the owner_session cookie when the session is recent (>= 30 days remaining)" do
      travel_to(login_time) do
        post session_path, params: { password: master_password }
        expect(owner_session_set_cookie_header).to be_present
      end

      travel_to(login_time + 100.days) do
        get settings_path
        expect(response).to have_http_status(:ok)
        expect(owner_session_set_cookie_header).to be_nil

        get root_path
        expect(response).to have_http_status(:ok)
        expect(owner_session_set_cookie_header).to be_nil
      end
    end

    it "renews the cookie on protected routes when fewer than 30 days remain and extends validity past 1 year" do
      travel_to(login_time) do
        post session_path, params: { password: master_password }
      end

      renewal_time = login_time + 340.days
      travel_to(renewal_time) do
        get settings_path
        expect(response).to have_http_status(:ok)

        header = owner_session_set_cookie_header
        expect(header).to be_present
        expect(header).to match(/httponly/i)
        expect(header).to match(/samesite=lax/i)

        expires_at = Time.httpdate(header.match(/expires=([^;]+)/i)[1])
        expect(expires_at).to be_within(5.seconds).of(renewal_time + 365.days)
      end

      # Past the original 365-day window, the renewed session remains valid without re-rewriting
      travel_to(login_time + 400.days) do
        get settings_path
        expect(response).to have_http_status(:ok)
        expect(owner_session_set_cookie_header).to be_nil
      end
    end

    it "also renews the cookie on guest-accessible routes (GET / and GET /shopping_list) when near expiration" do
      travel_to(login_time) do
        post session_path, params: { password: master_password }
      end

      renewal_time = login_time + 340.days
      travel_to(renewal_time) do
        get root_path
        expect(response).to have_http_status(:ok)
        expect(owner_session_set_cookie_header).to be_present
      end

      # Next request right after renewal should not rewrite again
      travel_to(renewal_time + 1.day) do
        get shopping_list_path
        expect(response).to have_http_status(:ok)
        expect(owner_session_set_cookie_header).to be_nil
      end
    end

    it "rejects a replayed expired cookie (>= 365 days old) and redirects to login without renewing" do
      raw_cookie = nil
      travel_to(login_time) do
        post session_path, params: { password: master_password }
        raw_cookie = CGI.escape(cookies[:owner_session])
        expect(raw_cookie).to be_present
      end

      # Control: the exact same raw Cookie header is accepted while unexpired
      travel_to(login_time + 10.days) do
        get settings_path, headers: { "Cookie" => "owner_session=#{raw_cookie}" }
        expect(response).to have_http_status(:ok)
      end

      travel_to(login_time + 366.days) do
        get settings_path, headers: { "Cookie" => "owner_session=#{raw_cookie}" }
        expect(response).to redirect_to(new_session_path)
        expect(owner_session_set_cookie_header).to be_nil
      end
    end

    it "deletes the cookie on DELETE /session even when the session is near expiration" do
      travel_to(login_time) do
        post session_path, params: { password: master_password }
      end

      travel_to(login_time + 340.days) do
        delete session_path
        expect(response).to redirect_to(new_session_path)

        header = owner_session_set_cookie_header
        expect(header).to be_present
        expect(header).to match(/\Aowner_session=;/)
      end

      travel_to(login_time + 340.days + 1.minute) do
        get settings_path
        expect(response).to redirect_to(new_session_path)
      end
    end

    it "does not write any owner_session cookie for unauthenticated guests" do
      [ root_path, shopping_list_path, dishes_path ].each do |path|
        get path
        expect(response).to have_http_status(:ok)
        expect(owner_session_set_cookie_header).to be_nil
      end
    end

    it "transparently accepts and upgrades a legacy plain-digest owner_session cookie" do
      legacy_cookie = build_encrypted_cookie_value(Digest::SHA256.hexdigest(master_password))

      travel_to(login_time) do
        get settings_path, headers: { "Cookie" => "owner_session=#{legacy_cookie}" }
        expect(response).to have_http_status(:ok)

        header = owner_session_set_cookie_header
        expect(header).to be_present
        expires_at = Time.httpdate(header.match(/expires=([^;]+)/i)[1])
        expect(expires_at).to be_within(5.seconds).of(login_time + 365.days)
      end
    end
  end
end
