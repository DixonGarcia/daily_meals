require "rails_helper"
require "base64"

RSpec.describe "Api::V1::Pantry", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:api_key) { ApiKey.create!(name: "Android Tasker") }
  let(:token) { api_key.token }
  let(:auth_headers) { { "Authorization" => "Bearer #{token}" } }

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
      stock_updated_at: 9.days.ago
    )
  end

  let!(:oil) do
    Ingredient.create!(
      name: "Aceite vegetal",
      supermarket_section: "Despensa",
      pantry_staple: true,
      stock_status: "low",
      stock_updated_at: 2.days.ago
    )
  end

  describe "GET /api/v1/pantry" do
    it "returns 401 unauthorized without a valid active Bearer token" do
      get api_v1_pantry_path
      expect(response).to have_http_status(:unauthorized)

      get api_v1_pantry_path, headers: { "Authorization" => "Bearer invalid-token" }
      expect(response).to have_http_status(:unauthorized)

      api_key.update!(active: false)
      get api_v1_pantry_path, headers: auth_headers
      expect(response).to have_http_status(:unauthorized)
    end

    it "returns active pantry inventory with English JSON keys and Spanish culinary values" do
      get api_v1_pantry_path, headers: auth_headers
      expect(response).to have_http_status(:ok)

      json = JSON.parse(response.body)
      expect(json.keys).to contain_exactly("updated_at", "counts", "items")
      expect(json["counts"]).to eq({
        "in_stock" => 1,
        "low" => 1,
        "stale_perishables" => 1
      })

      names = json["items"].map { |item| item["name"] }
      expect(names).to eq([ "Plátano maduro", "Aceite vegetal" ])

      first_item = json["items"].first
      expect(first_item.keys).to contain_exactly(
        "id", "name", "supermarket_section", "pantry_staple",
        "stock_status", "stock_quantity", "stock_updated_at", "stale"
      )
      expect(first_item["stale"]).to be(true)
      expect(first_item["stock_quantity"]).to eq("4 unidades")
      expect(api_key.reload.last_used_at).to be_present
    end

    it "supports filtering by status query parameter and rejects invalid statuses" do
      get api_v1_pantry_path(status: "low"), headers: auth_headers
      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["items"].map { |item| item["name"] }).to eq([ "Aceite vegetal" ])

      get api_v1_pantry_path(status: "all"), headers: auth_headers
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["items"].size).to eq(3)

      get api_v1_pantry_path(status: "invalid_value"), headers: auth_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to be_present
    end
  end

  describe "POST /api/v1/pantry" do
    let(:fake_client) { instance_double(GeminiClient) }

    before do
      allow(GeminiClient).to receive(:new).with(profile: :lite).and_return(fake_client)
    end

    it "returns 401 unauthorized without a valid Bearer token" do
      post api_v1_pantry_path,
           params: { text: "Compré pollo" }.to_json,
           headers: { "Content-Type" => "application/json" }

      expect(response).to have_http_status(:unauthorized)
    end

    it "applies JSON text pantry updates immediately by default (mode: apply)" do
      expect(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Listo, actualicé pechuga de pollo (1 kg) en tu despensa.",
        transcript: nil,
        changes: [
          {
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg"
          }
        ]
      })

      post api_v1_pantry_path,
           params: { text: "Compré 1 kg de pechuga de pollo" }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["status"]).to eq("applied")
      expect(json["mode"]).to eq("apply")
      expect(json["applied_count"]).to eq(1)
      expect(json["changes"].first["name"]).to eq("Pechuga de pollo")
      expect(chicken.reload.stock_status).to eq("in_stock")
      expect(chicken.stock_quantity).to eq("1 kg")
    end

    it "queues changes into a pantry AiChatSession without mutating ingredients when mode is queue" do
      expect(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Propongo marcar pechuga de pollo como disponible.",
        transcript: nil,
        changes: [
          {
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg"
          }
        ]
      })

      post api_v1_pantry_path,
           params: { text: "Compré pollo", mode: "queue" }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")

      expect(response).to have_http_status(:accepted)
      json = JSON.parse(response.body)
      expect(json["status"]).to eq("queued")
      expect(json["mode"]).to eq("queue")
      expect(json["review_url"]).to eq("/ai_chat?mode=pantry")
      expect(json["pending_count"]).to eq(1)
      expect(chicken.reload.stock_status).to eq("out_of_stock")
    end

    it "accepts JSON base64 audio payloads and discards raw audio after extraction" do
      expect(fake_client).to receive(:generate_pantry_update).with(
        hash_including(audio_bytes: "voice-bytes", audio_mime_type: "audio/mp4")
      ).and_return({
        reply: "Actualicé pechuga de pollo.",
        transcript: "Compré pollo",
        changes: [
          {
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "500 g"
          }
        ]
      })

      post api_v1_pantry_path,
           params: {
             audio_base64: Base64.strict_encode64("voice-bytes"),
             audio_mime_type: "audio/m4a"
           }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["transcript"]).to eq("Compré pollo")
      expect(json["applied_count"]).to eq(1)
    end

    it "accepts multipart/form-data audio uploads" do
      expect(fake_client).to receive(:generate_pantry_update).with(
        hash_including(audio_mime_type: "audio/webm")
      ).and_return({
        reply: "Actualicé pechuga de pollo.",
        transcript: "Tenemos pollo en la nevera",
        changes: [
          {
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg"
          }
        ]
      })

      Tempfile.create([ "pantry_voice", ".webm" ]) do |file|
        file.binmode
        file.write("webm-voice-note")
        file.rewind

        upload = Rack::Test::UploadedFile.new(file.path, "audio/webm")
        post api_v1_pantry_path,
             params: { audio: upload, mode: "apply" },
             headers: auth_headers
      end

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["transcript"]).to eq("Tenemos pollo en la nevera")
    end

    it "accepts raw binary audio/* request bodies with query mode parameter" do
      expect(fake_client).to receive(:generate_pantry_update).with(
        hash_including(audio_bytes: "raw-ogg-audio", audio_mime_type: "audio/ogg")
      ).and_return({
        reply: "Propongo marcar pechuga de pollo como disponible.",
        transcript: "Llegó el pollo",
        changes: [
          {
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg"
          }
        ]
      })

      post "#{api_v1_pantry_path}?mode=queue",
           params: "raw-ogg-audio",
           headers: auth_headers.merge("Content-Type" => "audio/ogg; codecs=opus")

      expect(response).to have_http_status(:accepted)
      expect(JSON.parse(response.body)["status"]).to eq("queued")
    end

    it "returns 413 Content Too Large when audio payload exceeds 2 MB" do
      expect(fake_client).not_to receive(:generate_pantry_update)

      oversized = "x" * (PantryCopilotService::MAX_AUDIO_BYTES + 1)
      post api_v1_pantry_path,
           params: oversized,
           headers: auth_headers.merge("Content-Type" => "audio/mp4")

      expect(response).to have_http_status(:content_too_large)
      expect(JSON.parse(response.body)["error"]).to be_present
    end

    it "returns 415 Unsupported Media Type for disallowed audio MIME types" do
      expect(fake_client).not_to receive(:generate_pantry_update)

      post api_v1_pantry_path,
           params: {
             audio_base64: Base64.strict_encode64("not-audio"),
             audio_mime_type: "application/pdf"
           }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")

      expect(response).to have_http_status(:unsupported_media_type)
      expect(JSON.parse(response.body)["error"]).to be_present
    end

    it "returns 422 Unprocessable Content for empty payloads or invalid mode" do
      post api_v1_pantry_path,
           params: {}.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:unprocessable_content)

      post api_v1_pantry_path,
           params: { text: "Compré pollo", mode: "unknown" }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:unprocessable_content)

      post api_v1_pantry_path,
           params: { audio: "not-an-uploaded-file" }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns 400 Bad Request with JSON error for malformed JSON payloads" do
      post api_v1_pantry_path,
           params: "{malformed-json",
           headers: auth_headers.merge("Content-Type" => "application/json")

      expect(response).to have_http_status(:bad_request)
      expect(JSON.parse(response.body)["error"]).to be_present
    end

    it "maps Gemini upstream errors to 502 Bad Gateway and 503 Service Unavailable" do
      allow(fake_client).to receive(:generate_pantry_update).and_raise(GeminiClient::ApiError, "Quota exceeded")
      post api_v1_pantry_path,
           params: { text: "Compré pollo" }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:bad_gateway)

      allow(fake_client).to receive(:generate_pantry_update).and_raise(GeminiClient::ConfigurationError, "Missing key")
      post api_v1_pantry_path,
           params: { text: "Compré pollo" }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:service_unavailable)
    end

    it "rate limits POST /api/v1/pantry to 15 requests per 5 minutes per API key" do
      counters = Hash.new(0)
      allow(Api::V1::PantryController.cache_store).to receive(:increment) do |key, amount, **_opts|
        counters[key] += amount
      end
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Sin cambios.",
        transcript: nil,
        changes: []
      })

      15.times do
        post api_v1_pantry_path,
             params: { text: "Nada nuevo" }.to_json,
             headers: auth_headers.merge("Content-Type" => "application/json")
        expect(response).to have_http_status(:ok)
      end

      post api_v1_pantry_path,
           params: { text: "Solicitud 16" }.to_json,
           headers: auth_headers.merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:too_many_requests)
      expect(JSON.parse(response.body)["error"]).to be_present

      # A second API key has its own independent rate-limit bucket
      other_key = ApiKey.create!(name: "Home Assistant")
      post api_v1_pantry_path,
           params: { text: "Desde otra llave" }.to_json,
           headers: { "Authorization" => "Bearer #{other_key.token}", "Content-Type" => "application/json" }
      expect(response).to have_http_status(:ok)
    end

    it "filters audio parameters from Rails logs" do
      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      filtered = filter.filter(audio_base64: "secret-base64", audio: "binary-blob", text: "Compré pollo")

      expect(filtered[:audio_base64]).to eq("[FILTERED]")
      expect(filtered[:audio]).to eq("[FILTERED]")
      expect(filtered[:text]).to eq("Compré pollo")
    end
  end
end
