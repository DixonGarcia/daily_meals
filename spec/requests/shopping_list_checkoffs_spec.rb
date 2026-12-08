require "rails_helper"

RSpec.describe "ShoppingListCheckoffs", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:chicken) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería") }
  let!(:potato) { Ingredient.create!(name: "Papa", supermarket_section: "Verdulería") }
  let(:now) { Time.utc(2026, 12, 8, 15, 0, 0) }

  before { travel_to now }
  after { travel_back }

  describe "GET /shopping_list/checkoffs" do
    it "returns persisted week checkoffs with ETag and responds 304 Not Modified when unchanged" do
      ShoppingListCheckoff.create!(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: now - 30.seconds
      )

      get shopping_list_checkoffs_path(week: "2026-W50"), headers: { "Accept" => "application/json" }

      expect(response).to have_http_status(:ok)
      etag = response.headers["ETag"]
      expect(etag).to be_present

      body = JSON.parse(response.body)
      expect(body["week_key"]).to eq("2026-W50")
      expect(body.dig("checkoffs", "ing-#{chicken.id}", "checked")).to be(true)
      expect(body["server_time"]).to be_present

      # Conditional GET with matching ETag returns 304 Not Modified
      get shopping_list_checkoffs_path(week: "2026-W50"), headers: {
        "Accept" => "application/json",
        "If-None-Match" => etag
      }
      expect(response).to have_http_status(:not_modified)
      expect(response.body).to be_empty

      # Conditional GET with comma-separated If-None-Match list returns 304 Not Modified
      get shopping_list_checkoffs_path(week: "2026-W50"), headers: {
        "Accept" => "application/json",
        "If-None-Match" => %("other-etag", #{etag})
      }
      expect(response).to have_http_status(:not_modified)
      expect(response.body).to be_empty

      # Updating a check-off invalidates the ETag and returns 200 OK
      ShoppingListCheckoff.create!(
        week_key: "2026-W50",
        ingredient: potato,
        checked: true,
        client_updated_at: now
      )

      get shopping_list_checkoffs_path(week: "2026-W50"), headers: {
        "Accept" => "application/json",
        "If-None-Match" => etag
      }
      expect(response).to have_http_status(:ok)
      expect(response.headers["ETag"]).not_to eq(etag)
      updated_body = JSON.parse(response.body)
      expect(updated_body.dig("checkoffs", "ing-#{potato.id}", "checked")).to be(true)
    end

    it "returns 422 unprocessable_content for missing or invalid week key" do
      get shopping_list_checkoffs_path(week: "invalid-week"), headers: { "Accept" => "application/json" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to be_present
    end

    it "returns 422 unprocessable_content with localized Spanish error when week_key is missing" do
      post sync_shopping_list_checkoffs_path,
           params: { changes: [] },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(I18n.t("shopping_lists.sync.invalid_payload"))
    end

    it "returns 422 unprocessable_content when changes exceed MAX_CHANGES_PER_SYNC" do
      oversized = Array.new(ShoppingListCheckoffSyncService::MAX_CHANGES_PER_SYNC + 1) do
        { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) }
      end

      post sync_shopping_list_checkoffs_path,
           params: { week_key: "2026-W50", changes: oversized },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(
        I18n.t("shopping_lists.sync.too_many_changes", max: ShoppingListCheckoffSyncService::MAX_CHANGES_PER_SYNC)
      )
    end

    it "returns 401 unauthorized for unauthenticated JSON requests without writing to DB", :unauthenticated do
      expect {
        get shopping_list_checkoffs_path(week: "2026-W50"), headers: { "Accept" => "application/json" }
      }.not_to change(ShoppingListCheckoff, :count)

      expect(response).to have_http_status(:unauthorized)
      body = JSON.parse(response.body)
      expect(body["error"]).to eq(I18n.t("sessions.controller.unauthenticated"))
      expect(body["login_url"]).to eq(new_session_path)
    end

    it "redirects unauthenticated HTML requests to login", :unauthenticated do
      get shopping_list_checkoffs_path(week: "2026-W50")

      expect(response).to redirect_to(new_session_path)
    end
  end

  describe "POST /shopping_list/checkoffs/sync" do
    it "persists check-off changes with LWW semantics and returns canonical server state" do
      post sync_shopping_list_checkoffs_path,
           params: {
             week_key: "2026-W50",
             changes: [
               { ingredient_id: chicken.id, checked: true, client_updated_at: (now - 10.seconds).iso8601(3) },
               { ingredient_id: potato.id, checked: false, client_updated_at: (now - 5.seconds).iso8601(3) }
             ]
           },
           as: :json

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["week_key"]).to eq("2026-W50")
      expect(body["applied_count"]).to eq(2)
      expect(body["stale_count"]).to eq(0)
      expect(body.dig("checkoffs", "ing-#{chicken.id}", "checked")).to be(true)
      expect(body.dig("checkoffs", "ing-#{potato.id}", "checked")).to be(false)
      sync_etag = response.headers["ETag"]
      expect(sync_etag).to be_present

      # ETag returned by sync matches immediate conditional GET (304 Not Modified)
      get shopping_list_checkoffs_path(week: "2026-W50"), headers: {
        "Accept" => "application/json",
        "If-None-Match" => sync_etag
      }
      expect(response).to have_http_status(:not_modified)
    end

    it "returns 422 unprocessable_content when week_key is invalid" do
      post sync_shopping_list_checkoffs_path,
           params: {
             week_key: "not-a-week",
             changes: [
               { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) }
             ]
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to be_present
    end

    it "returns 422 unprocessable_content with localized Spanish error when week_key is missing" do
      post sync_shopping_list_checkoffs_path,
           params: { changes: [] },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(I18n.t("shopping_lists.sync.invalid_payload"))
    end

    it "returns 422 unprocessable_content when changes exceed MAX_CHANGES_PER_SYNC" do
      oversized = Array.new(ShoppingListCheckoffSyncService::MAX_CHANGES_PER_SYNC + 1) do
        { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) }
      end

      post sync_shopping_list_checkoffs_path,
           params: { week_key: "2026-W50", changes: oversized },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(
        I18n.t("shopping_lists.sync.too_many_changes", max: ShoppingListCheckoffSyncService::MAX_CHANGES_PER_SYNC)
      )
    end

    it "returns 401 unauthorized for unauthenticated JSON sync and writes zero DB rows", :unauthenticated do
      expect {
        post sync_shopping_list_checkoffs_path,
             params: {
               week_key: "2026-W50",
               changes: [
                 { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) }
               ]
             },
             as: :json
      }.not_to change(ShoppingListCheckoff, :count)

      expect(response).to have_http_status(:unauthorized)
      body = JSON.parse(response.body)
      expect(body["error"]).to eq(I18n.t("sessions.controller.unauthenticated"))
    end
  end
end
