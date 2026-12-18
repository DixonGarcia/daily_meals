require "rails_helper"

RSpec.describe "Pantry::Items", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:catalog_ingredient) do
    Ingredient.create!(
      name: "Pechuga de pollo",
      supermarket_section: "Carnicería",
      pantry_staple: false,
      stock_status: "in_stock",
      stock_quantity: "1 kg",
      stock_updated_at: 1.day.ago
    )
  end

  describe "POST /pantry/items" do
    it "creates an ad-hoc pantry item via JSON without polluting Ingredient" do
      travel_to Time.zone.local(2026, 12, 9, 15, 0, 0) do
        expect {
          post pantry_items_path,
               params: {
                 pantry_item: {
                   name: "Sobras de pasta",
                   stock_status: "in_stock",
                   stock_quantity: "2 porciones",
                   notes: "Hecha ayer"
                 }
               },
               as: :json
        }.to change(PantryItem, :count).by(1).and change(Ingredient, :count).by(0)

        expect(response).to have_http_status(:created)
        body = JSON.parse(response.body)
        expect(body["name"]).to eq("Sobras de pasta")
        expect(body["stock_status"]).to eq("in_stock")
        expect(body["stock_quantity"]).to eq("2 porciones")
        expect(body["notes"]).to eq("Hecha ayer")
        expect(body["stale_perishable"]).to be(false)
      end
    end

    it "deduplicates case-insensitively and updates the existing PantryItem" do
      existing = PantryItem.create!(name: "Salsa preparada", stock_status: "out_of_stock")

      expect {
        post pantry_items_path,
             params: {
               pantry_item: {
                 name: "  salsa PREPARADA ",
                 stock_status: "low",
                 stock_quantity: "Media taza"
               }
             },
             as: :json
      }.not_to change(PantryItem, :count)

      expect(response).to have_http_status(:created)
      expect(existing.reload.stock_status).to eq("low")
      expect(existing.stock_quantity).to eq("Media taza")
    end

    it "returns unprocessable_content when name is blank or status is invalid" do
      post pantry_items_path,
           params: { pantry_item: { name: "", stock_status: "in_stock" } },
           as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to be_present

      post pantry_items_path,
           params: { pantry_item: { name: "Sobras", stock_status: "out_of_stock" } },
           as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "PATCH /pantry/items/:id" do
    let!(:leftover) do
      PantryItem.create!(
        name: "Sobras de carne mechada",
        stock_status: "in_stock",
        stock_quantity: "2 tazas",
        notes: "En tupper azul",
        stock_updated_at: 8.days.ago
      )
    end

    it "updates stock_status without overwriting omitted quantity/notes and clears stale flag" do
      patch pantry_item_path(leftover),
            params: { pantry_item: { stock_status: "low" } },
            as: :json

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["stock_status"]).to eq("low")
      expect(body["stock_quantity"]).to eq("2 tazas")
      expect(body["stale_perishable"]).to be(false)
      expect(leftover.reload.notes).to eq("En tupper azul")
    end

    it "updates inline stock_quantity without altering stock_status" do
      patch pantry_item_path(leftover),
            params: { pantry_item: { stock_quantity: "1 porción" } },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(leftover.reload.stock_status).to eq("in_stock")
      expect(leftover.stock_quantity).to eq("1 porción")
    end
  end

  describe "DELETE /pantry/items/:id" do
    let!(:leftover) { PantryItem.create!(name: "Sopa de verduras", stock_status: "in_stock") }

    it "destroys the ad-hoc pantry item via JSON" do
      expect {
        delete pantry_item_path(leftover), as: :json
      }.to change(PantryItem, :count).by(-1)

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["deleted"]).to be(true)
    end
  end

  describe "POST /pantry/clear_stale (unified cleanup)" do
    it "clears both stale catalog perishables and stale ad-hoc leftovers atomically" do
      stale_ing = Ingredient.create!(
        name: "Cilantro fresco",
        supermarket_section: "Verdulería",
        pantry_staple: false,
        stock_status: "in_stock",
        stock_quantity: "1 manojo",
        stock_updated_at: 9.days.ago
      )
      stale_leftover = PantryItem.create!(
        name: "Sobras de pasta",
        stock_status: "in_stock",
        stock_quantity: "2 porciones",
        stock_updated_at: 8.days.ago
      )
      fresh_leftover = PantryItem.create!(
        name: "Salsa de ajo",
        stock_status: "in_stock",
        stock_quantity: "1 frasco",
        stock_updated_at: 2.days.ago
      )

      post pantry_clear_stale_path, params: { return_to: "settings" }

      expect(response).to redirect_to(settings_path(tab: "pantry"))
      expect(stale_ing.reload.stock_status).to eq("out_of_stock")
      expect(stale_leftover.reload.stock_status).to eq("out_of_stock")
      expect(stale_leftover.stock_quantity).to be_nil
      expect(fresh_leftover.reload.stock_status).to eq("in_stock")
    end
  end

  describe "Variant 1 UI rendering and catalog isolation" do
    let!(:leftover) do
      PantryItem.create!(
        name: "Sobras de pasta al pesto",
        stock_status: "in_stock",
        stock_quantity: "2 porciones",
        notes: "Hecha ayer",
        stock_updated_at: 1.day.ago
      )
    end

    it "renders the priority leftovers block above catalog sections in /settings?tab=pantry" do
      get settings_path(tab: "pantry")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("settings-pantry-ad-hoc-section")
      expect(response.body).to include("Sobras de pasta al pesto")
      expect(response.body).to include("2 porciones")
      expect(response.body).to include('data-entry-mode="ad_hoc"')
      expect(response.body.index("settings-pantry-ad-hoc-section")).to be < response.body.index("settings-pantry-sections")
    end

    it "renders ad-hoc leftovers in /ai_chat?mode=pantry&tab=inventory" do
      get ai_chat_path(mode: "pantry", tab: "inventory")

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Sobras de pasta al pesto")
      expect(response.body).to include('data-payload-key="pantry_item"')
    end

    it "never pollutes /dishes/new ingredient dropdowns with ad-hoc PantryItem records" do
      get new_dish_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Pechuga de pollo")
      expect(response.body).not_to include("Sobras de pasta al pesto")
    end
  end

  describe "guest isolation", :unauthenticated do
    it "blocks unauthenticated users from creating, updating, or deleting pantry items" do
      item = PantryItem.create!(name: "Sobras privadas", stock_status: "in_stock")

      expect {
        post pantry_items_path, params: { pantry_item: { name: "Intruso", stock_status: "in_stock" } }
      }.not_to change(PantryItem, :count)
      expect(response).to redirect_to(new_session_path)

      post pantry_items_path, params: { pantry_item: { name: "Intruso", stock_status: "in_stock" } }, as: :json
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["redirect_url"]).to eq(new_session_path)

      patch pantry_item_path(item), params: { pantry_item: { stock_status: "low" } }, as: :json
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["redirect_url"]).to eq(new_session_path)
      expect(item.reload.stock_status).to eq("in_stock")

      delete pantry_item_path(item), as: :json
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["redirect_url"]).to eq(new_session_path)
      expect(PantryItem.exists?(item.id)).to be(true)
    end
  end
end
