require 'rails_helper'

RSpec.describe "Sessions & Single-Owner Access Control", type: :request, unauthenticated: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:master_password) { "super-secret-owner-key-2026" }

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
      expect(response.headers["Set-Cookie"].to_s).not_to include("owner_session=")
    end
  end

  describe "Rolling 365-day owner session cookie" do
    it "issues an HttpOnly SameSite=Lax cookie expiring in ~365 days and throttles renewal within 24 hours" do
      travel_to Time.zone.local(2026, 12, 9, 10, 0, 0) do
        post session_path, params: { password: master_password }
        expect(response).to redirect_to(root_path)

        set_cookie = Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("owner_session=") }
        expect(set_cookie).to be_present
        expect(set_cookie.downcase).to include("httponly")
        expect(set_cookie.downcase).to include("samesite=lax")

        expires_match = set_cookie.match(/expires=([^;]+)/i)
        expect(expires_match).to be_present
        expires_at = Time.httpdate(expires_match[1])
        expect(expires_at).to be_within(5.seconds).of(365.days.from_now)

        # Within 24h: should NOT re-issue owner_session cookie
        travel 12.hours
        get root_path
        expect(response).to have_http_status(:ok)
        renewed_cookie = Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("owner_session=") }
        expect(renewed_cookie).to be_nil

        # After 24h: should slide expiration forward to +365 days from the new request time
        travel 13.hours
        get root_path
        expect(response).to have_http_status(:ok)
        slid_cookie = Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("owner_session=") }
        expect(slid_cookie).to be_present
        slid_expires_at = Time.httpdate(slid_cookie.match(/expires=([^;]+)/i)[1])
        expect(slid_expires_at).to be_within(5.seconds).of(365.days.from_now)
      end
    end

    it "stays authenticated beyond 60 days when used periodically and accepts legacy plain-digest cookies" do
      travel_to Time.zone.local(2026, 12, 9, 10, 0, 0) do
        # Simulate a legacy 60-day plain-digest encrypted cookie
        cookie_jar = ActionDispatch::Request.new(Rails.application.env_config.deep_dup).cookie_jar
        cookie_jar.encrypted[:owner_session] = {
          value: Digest::SHA256.hexdigest(master_password),
          expires: 60.days.from_now
        }
        cookies[:owner_session] = cookie_jar[:owner_session]

        get settings_path
        expect(response).to have_http_status(:ok)

        # Upgraded seamlessly to rolling 365-day cookie on first authenticated request
        upgraded_cookie = Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("owner_session=") }
        expect(upgraded_cookie).to be_present
        upgraded_expires_at = Time.httpdate(upgraded_cookie.match(/expires=([^;]+)/i)[1])
        expect(upgraded_expires_at).to be_within(5.seconds).of(365.days.from_now)

        # Continues staying authenticated beyond the old 60-day boundary via rolling renewal
        travel 40.days
        get settings_path
        expect(response).to have_http_status(:ok)

        travel 40.days
        get settings_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include(I18n.t("settings.show.logout"))
        rolled_cookie = Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("owner_session=") }
        expect(rolled_cookie).to be_present
        rolled_expires_at = Time.httpdate(rolled_cookie.match(/expires=([^;]+)/i)[1])
        expect(rolled_expires_at).to be_within(5.seconds).of(365.days.from_now)
      end
    end

    it "never sets an owner_session cookie for unauthenticated guests" do
      get root_path
      expect(response).to have_http_status(:ok)
      set_cookie = Array(response.headers["Set-Cookie"]).find { |c| c.start_with?("owner_session=") }
      expect(set_cookie).to be_nil
    end
  end
end
