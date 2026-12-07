require "rails_helper"

RSpec.describe "Pantry::Ingredients", type: :request do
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
      stock_status: "in_stock",
      stock_quantity: "4 unidades",
      stock_updated_at: 8.days.ago
    )
  end
  let!(:rice) do
    Ingredient.create!(
      name: "Arroz blanco",
      supermarket_section: "Víveres",
      pantry_staple: true,
      stock_status: "in_stock",
      stock_updated_at: 14.days.ago
    )
  end

  describe "PATCH /pantry/ingredients/:id" do
    it "updates stock_status via JSON and returns updated state" do
      patch pantry_ingredient_path(chicken),
            params: { ingredient: { stock_status: "in_stock", stock_quantity: "1 kg" } },
            as: :json

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["stock_status"]).to eq("in_stock")
      expect(body["stock_quantity"]).to eq("1 kg")
      expect(chicken.reload.stock_status).to eq("in_stock")
    end

    it "rejects invalid stock_status with unprocessable_content" do
      patch pantry_ingredient_path(chicken),
            params: { ingredient: { stock_status: "invalid" } },
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "redirects back to /settings?tab=pantry when return_to=settings on HTML requests and ignores unsafe return_to values" do
      patch pantry_ingredient_path(chicken),
            params: { return_to: "settings", ingredient: { stock_status: "in_stock" } }
      expect(response).to redirect_to(settings_path(tab: "pantry"))

      patch pantry_ingredient_path(chicken),
            params: { return_to: "settings", ingredient: { stock_status: "invalid" } }
      expect(response).to redirect_to(settings_path(tab: "pantry"))

      patch pantry_ingredient_path(chicken),
            params: { return_to: "https://evil.example/phish", ingredient: { stock_status: "low" } }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry", tab: "inventory"))
    end
  end

  describe "POST /pantry/clear_stale" do
    it "marks stale perishables out_of_stock while keeping pantry staples intact" do
      post pantry_clear_stale_path

      expect(response).to redirect_to(ai_chat_path(mode: "pantry", tab: "inventory"))
      expect(plantain.reload.stock_status).to eq("out_of_stock")
      expect(plantain.stock_quantity).to be_nil
      expect(rice.reload.stock_status).to eq("in_stock")
    end

    it "redirects back to /settings?tab=pantry when return_to=settings and falls back for unknown return_to" do
      post pantry_clear_stale_path, params: { return_to: "settings" }
      expect(response).to redirect_to(settings_path(tab: "pantry"))
      expect(plantain.reload.stock_status).to eq("out_of_stock")

      post pantry_clear_stale_path, params: { return_to: "//evil.example" }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry", tab: "inventory"))
    end
  end

  describe "POST /pantry/restock_from_shopping" do
    it "bulk marks checked ingredients as in_stock with fresh quantities" do
      post pantry_restock_from_shopping_path,
           params: {
             items: [
               { ingredient_id: chicken.id, quantity: "500g" },
               { ingredient_id: rice.id, quantity: "1 kg" }
             ]
           },
           as: :json

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["updated_count"]).to eq(2)
      expect(chicken.reload.stock_status).to eq("in_stock")
      expect(chicken.stock_quantity).to eq("500g")
      expect(rice.reload.stock_status).to eq("in_stock")
      expect(rice.stock_quantity).to be_nil
    end

    it "returns unprocessable_content when items list is empty" do
      post pantry_restock_from_shopping_path, params: { items: [] }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "deduplicates duplicate ingredient_ids and truncates quantities over 120 characters" do
      long_qty = "x" * 150
      post pantry_restock_from_shopping_path,
           params: {
             items: [
               { ingredient_id: chicken.id, quantity: "500g" },
               { ingredient_id: chicken.id, quantity: long_qty }
             ]
           },
           as: :json

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["updated_count"]).to eq(1)
      expect(chicken.reload.stock_quantity.length).to eq(120)
    end
  end

  describe "Guest access protection", unauthenticated: true do
    it "redirects unauthenticated requests to login and mutates zero records" do
      patch pantry_ingredient_path(chicken), params: { ingredient: { stock_status: "in_stock" } }
      expect(response).to redirect_to(new_session_path)
      expect(chicken.reload.stock_status).to eq("out_of_stock")

      post pantry_clear_stale_path
      expect(response).to redirect_to(new_session_path)
      expect(plantain.reload.stock_status).to eq("in_stock")

      post pantry_restock_from_shopping_path, params: { items: [ { ingredient_id: chicken.id, quantity: "1 kg" } ] }
      expect(response).to redirect_to(new_session_path)
      expect(chicken.reload.stock_status).to eq("out_of_stock")
    end
  end
end
