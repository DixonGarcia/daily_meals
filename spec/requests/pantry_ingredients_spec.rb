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

  describe "POST /pantry/ingredients" do
    it "adds an existing fresh ingredient via JSON with status and quantity" do
      travel_to Time.zone.local(2026, 12, 7, 15, 0, 0) do
        post pantry_ingredients_path,
             params: {
               pantry_entry: {
                 mode: "existing",
                 ingredient_id: chicken.id,
                 stock_status: "in_stock",
                 stock_quantity: "1.5 kg"
               }
             },
             as: :json

        expect(response).to have_http_status(:created)
        body = JSON.parse(response.body)
        expect(body["id"]).to eq(chicken.id)
        expect(body["stock_status"]).to eq("in_stock")
        expect(body["stock_quantity"]).to eq("1.5 kg")
        expect(chicken.reload.stock_status).to eq("in_stock")
        expect(chicken.stock_quantity).to eq("1.5 kg")
        expect(chicken.stock_updated_at).to eq(Time.current)
      end
    end

    it "creates a new ingredient via JSON and enforces the pantry_staple quantity rule" do
      expect {
        post pantry_ingredients_path,
             params: {
               pantry_entry: {
                 mode: "new",
                 name: "Lentejas",
                 supermarket_section: "Víveres",
                 pantry_staple: "1",
                 stock_status: "in_stock",
                 stock_quantity: "1 kg"
               }
             },
             as: :json
      }.to change(Ingredient, :count).by(1)

      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body["name"]).to eq("Lentejas")
      expect(body["pantry_staple"]).to be(true)
      expect(body["stock_quantity"]).to be_nil
    end

    it "deduplicates case-insensitively on new mode without creating duplicates" do
      expect {
        post pantry_ingredients_path,
             params: {
               pantry_entry: {
                 mode: "new",
                 name: "pechuga de pollo",
                 supermarket_section: "Carnicería",
                 pantry_staple: "0",
                 stock_status: "low",
                 stock_quantity: "300 g"
               }
             },
             as: :json
      }.not_to change(Ingredient, :count)

      expect(response).to have_http_status(:created)
      expect(chicken.reload.stock_status).to eq("low")
      expect(chicken.stock_quantity).to eq("300 g")
    end

    it "returns unprocessable_content on invalid Quick Add payloads" do
      post pantry_ingredients_path,
           params: {
             pantry_entry: {
               mode: "new",
               name: "",
               supermarket_section: "Verdulería",
               stock_status: "in_stock"
             }
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(I18n.t("pantry.manual_entry.name_required"))

      post pantry_ingredients_path,
           params: {
             pantry_entry: {
               mode: "bogus",
               ingredient_id: chicken.id,
               stock_status: "in_stock"
             }
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(I18n.t("pantry.manual_entry.invalid_mode"))

      post pantry_ingredients_path,
           params: {
             pantry_entry: {
               mode: "existing",
               ingredient_id: chicken.id,
               stock_status: "out_of_stock"
             }
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(I18n.t("pantry.manual_entry.invalid_status"))
    end

    it "redirects back to /settings?tab=pantry on HTML requests when return_to=settings and ignores unsafe return_to" do
      post pantry_ingredients_path,
           params: {
             return_to: "settings",
             pantry_entry: {
               mode: "existing",
               ingredient_id: chicken.id,
               stock_status: "in_stock",
               stock_quantity: "2 bandejas"
             }
           }

      expect(response).to redirect_to(settings_path(tab: "pantry"))
      expect(chicken.reload.stock_status).to eq("in_stock")
      expect(chicken.stock_quantity).to eq("2 bandejas")

      post pantry_ingredients_path,
           params: {
             return_to: "settings",
             pantry_entry: {
               mode: "new",
               name: "",
               supermarket_section: "Verdulería",
               stock_status: "in_stock"
             }
           }
      expect(response).to redirect_to(settings_path(tab: "pantry"))
      expect(flash[:alert]).to eq(I18n.t("pantry.manual_entry.name_required"))

      post pantry_ingredients_path,
           params: {
             return_to: "https://evil.example/phish",
             pantry_entry: {
               mode: "existing",
               ingredient_id: chicken.id,
               stock_status: "low"
             }
           }
      expect(response).to redirect_to(ai_chat_path(mode: "pantry", tab: "inventory"))
    end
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

    it "updates or clears stock_quantity inline without overwriting stock_status and refreshes stale timestamp" do
      travel_to Time.zone.local(2026, 12, 7, 16, 0, 0) do
        plantain.update!(stock_updated_at: 8.days.ago)
        expect(plantain.stale_perishable?).to be(true)

        patch pantry_ingredient_path(plantain),
              params: { ingredient: { stock_quantity: "2 unidades" } },
              as: :json

        expect(response).to have_http_status(:ok)
        body = JSON.parse(response.body)
        expect(body["stock_status"]).to eq("in_stock")
        expect(body["stock_quantity"]).to eq("2 unidades")
        expect(body["stale_perishable"]).to be(false)
        expect(plantain.reload.stock_status).to eq("in_stock")
        expect(plantain.stock_quantity).to eq("2 unidades")
        expect(plantain.stock_updated_at).to eq(Time.current)

        patch pantry_ingredient_path(plantain),
              params: { ingredient: { stock_quantity: "" } },
              as: :json

        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)["stock_quantity"]).to be_nil
        expect(plantain.reload.stock_status).to eq("in_stock")
        expect(plantain.stock_quantity).to be_nil
      end
    end

    it "keeps stock_quantity nil for pantry staples on inline quantity PATCH" do
      patch pantry_ingredient_path(rice),
            params: { ingredient: { stock_quantity: "3 kg" } },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["stock_quantity"]).to be_nil
      expect(rice.reload.stock_quantity).to be_nil
    end

    it "rejects stock_quantity over 120 characters with a Spanish unprocessable_content error" do
      patch pantry_ingredient_path(plantain),
            params: { ingredient: { stock_quantity: "x" * 121 } },
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
      error_msg = JSON.parse(response.body)["error"]
      expect(error_msg).to include(I18n.t("activerecord.attributes.ingredient.stock_quantity"))
      expect(error_msg).to include(I18n.t("errors.messages.too_long.other", count: 120))
      expect(plantain.reload.stock_quantity).to eq("4 unidades")
    end

    it "rejects unpermitted ingredient update payloads with bad_request and mutates nothing" do
      patch pantry_ingredient_path(plantain),
            params: { ingredient: { name: "Intento no permitido" } },
            as: :json

      expect(response).to have_http_status(:bad_request)
      expect(plantain.reload.name).to eq("Plátano maduro")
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
      expect {
        post pantry_ingredients_path,
             params: {
               pantry_entry: {
                 mode: "new",
                 name: "Aguacate intruso",
                 supermarket_section: "Verdulería",
                 stock_status: "in_stock"
               }
             }
      }.not_to change(Ingredient, :count)
      expect(response).to redirect_to(new_session_path)

      patch pantry_ingredient_path(chicken), params: { ingredient: { stock_status: "in_stock" } }
      expect(response).to redirect_to(new_session_path)
      expect(chicken.reload.stock_status).to eq("out_of_stock")

      patch pantry_ingredient_path(plantain), params: { ingredient: { stock_quantity: "99 kg" } }
      expect(response).to redirect_to(new_session_path)
      expect(plantain.reload.stock_quantity).to eq("4 unidades")

      post pantry_clear_stale_path
      expect(response).to redirect_to(new_session_path)
      expect(plantain.reload.stock_status).to eq("in_stock")

      post pantry_restock_from_shopping_path, params: { items: [ { ingredient_id: chicken.id, quantity: "1 kg" } ] }
      expect(response).to redirect_to(new_session_path)
      expect(chicken.reload.stock_status).to eq("out_of_stock")
    end
  end
end
