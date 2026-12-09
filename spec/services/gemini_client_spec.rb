require 'rails_helper'

RSpec.describe GeminiClient do
  describe "DISCUSSION_SCHEMA" do
    it "does not include meal_plan and requires reply, new_dishes, shortlisted_dish_ids, and ready_to_generate" do
      expect(described_class::DISCUSSION_SCHEMA[:properties]).not_to have_key(:meal_plan)
      expect(described_class::DISCUSSION_SCHEMA[:required]).to contain_exactly(
        "reply", "new_dishes", "shortlisted_dish_ids", "ready_to_generate"
      )
    end
  end

  describe "#generate_discussion_response" do
    it "sends DISCUSSION_SCHEMA and parses shortlisted items and ready_to_generate" do
      fake_body = {
        candidates: [
          {
            content: {
              parts: [
                {
                  text: {
                    reply: "¡Genial! Anoto Pollo guisado y Taco de pescado. ¿Qué proteína tienes para el jueves?",
                    new_dishes: [
                      {
                        name: "Taco de pescado",
                        categories: [ "Dinner" ],
                        ingredients: [
                          { name: "Pescado", supermarket_section: "Carnicería", suggested_quantity: "150g" }
                        ]
                      }
                    ],
                    shortlisted_dish_ids: [ 12 ],
                    shortlisted_new_dish_names: [ "Taco de pescado" ],
                    ready_to_generate: true
                  }.to_json
                }
              ]
            }
          }
        ]
      }.to_json

      fake_response = instance_double(Net::HTTPOK, body: fake_body, code: "200")
      allow(fake_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)

      captured_request = nil
      http_double = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:use_ssl=)
      allow(http_double).to receive(:open_timeout=)
      allow(http_double).to receive(:read_timeout=)
      allow(http_double).to receive(:request) do |req|
        captured_request = req
        fake_response
      end

      client = described_class.new(api_key: "test-gemini-key")
      result = client.generate_discussion_response(
        system_instruction: "Phase 1 prompt",
        messages: [ { role: "user", content: "Tengo pescado y pollo" } ]
      )

      sent_body = JSON.parse(captured_request.body)
      schema_props = sent_body.dig("generationConfig", "responseSchema", "properties")
      expect(schema_props).not_to have_key("meal_plan")
      expect(schema_props).to have_key("shortlisted_dish_ids")

      expect(result[:reply]).to include("Pollo guisado")
      expect(result[:shortlisted_dish_ids]).to eq([ 12 ])
      expect(result[:shortlisted_new_dish_names]).to eq([ "Taco de pescado" ])
      expect(result[:new_dishes].size).to eq(1)
      expect(result[:ready_to_generate]).to be true
    end
  end

  describe "#generate_plan_response" do
    it "raises ConfigurationError when GEMINI_API_KEY is blank" do
      client = described_class.new(api_key: "")
      expect {
        client.generate_plan_response(system_instruction: "System", messages: [ { role: "user", content: "Hola" } ])
      }.to raise_error(GeminiClient::ConfigurationError)
    end

    it "parses the structured JSON response from Gemini API" do
      fake_body = {
        candidates: [
          {
            content: {
              parts: [
                {
                  text: {
                    reply: "Aquí tienes tu menú de lunes a viernes.",
                    meal_plan: [
                      { day: "Monday", lunch_dish_id: 1, dinner_dish_id: 2 }
                    ]
                  }.to_json
                }
              ]
            }
          }
        ]
      }.to_json

      fake_response = instance_double(Net::HTTPOK, is_a?: true, body: fake_body, code: "200")
      allow(fake_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)

      http_double = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:use_ssl=)
      allow(http_double).to receive(:open_timeout=)
      allow(http_double).to receive(:read_timeout=)
      allow(http_double).to receive(:request).and_return(fake_response)

      client = described_class.new(api_key: "test-gemini-key", model: "gemini-2.5-flash")
      result = client.generate_plan_response(
        system_instruction: "Eres un asistente culinario.",
        messages: [ { role: "user", content: "Planifica lunes" } ]
      )

      expect(result[:reply]).to eq("Aquí tienes tu menú de lunes a viernes.")
      expect(result[:meal_plan]).to eq([ { "day" => "Monday", "lunch_dish_id" => 1, "dinner_dish_id" => 2 } ])
    end

    it "raises ApiError when the HTTP response is unsuccessful" do
      fake_response = instance_double(Net::HTTPBadRequest, body: '{"error":"invalid"}', code: "400")
      allow(fake_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(false)

      http_double = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:use_ssl=)
      allow(http_double).to receive(:open_timeout=)
      allow(http_double).to receive(:read_timeout=)
      allow(http_double).to receive(:request).and_return(fake_response)

      client = described_class.new(api_key: "test-gemini-key")
      expect {
        client.generate_plan_response(system_instruction: "Sys", messages: [ { role: "user", content: "Hola" } ])
      }.to raise_error(GeminiClient::ApiError)
    end

    it "automatically falls back to DEFAULT_MODEL when a custom model returns HTTP 404" do
      not_found_response = instance_double(Net::HTTPNotFound, body: '{"error":{"code":404}}', code: "404")
      allow(not_found_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(false)

      ok_body = {
        candidates: [
          {
            content: {
              parts: [
                {
                  text: {
                    reply: "Respuesta usando modelo de respaldo.",
                    meal_plan: []
                  }.to_json
                }
              ]
            }
          }
        ]
      }.to_json
      ok_response = instance_double(Net::HTTPOK, body: ok_body, code: "200")
      allow(ok_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)

      http_double = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:use_ssl=)
      allow(http_double).to receive(:open_timeout=)
      allow(http_double).to receive(:read_timeout=)
      allow(http_double).to receive(:request).and_return(not_found_response, ok_response)

      client = described_class.new(api_key: "test-gemini-key", model: "gemini-legacy-404-model")
      result = client.generate_plan_response(system_instruction: "Sys", messages: [ { role: "user", content: "Hola" } ])

      expect(result[:reply]).to eq("Respuesta usando modelo de respaldo.")
    end
  end

  describe "#suggest_dish_ingredients" do
    it "parses suggested category and ingredients from Gemini" do
      fake_body = {
        candidates: [
          {
            content: {
              parts: [
                {
                  text: {
                    category: "Lunch",
                    ingredients: [
                      { name: "Pechuga de pollo", supermarket_section: "Carnicería", suggested_quantity: "500g" },
                      { name: "Curry en polvo", supermarket_section: "Despensa", suggested_quantity: "2 cdas" }
                    ]
                  }.to_json
                }
              ]
            }
          }
        ]
      }.to_json

      fake_response = instance_double(Net::HTTPOK, body: fake_body, code: "200")
      allow(fake_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)

      http_double = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:use_ssl=)
      allow(http_double).to receive(:open_timeout=)
      allow(http_double).to receive(:read_timeout=)
      allow(http_double).to receive(:request).and_return(fake_response)

      client = described_class.new(api_key: "test-gemini-key")
      result = client.suggest_dish_ingredients(dish_name: "Pollo al curry", existing_ingredients: [])

      expect(result[:category]).to eq("Lunch")
      expect(result[:ingredients].size).to eq(2)
      expect(result[:ingredients].first["name"]).to eq("Pechuga de pollo")
    end
  end

  describe "dual-model routing and #generate_pantry_update" do
    it "routes :menu profile to DEFAULT_MENU_MODEL and :lite profile to DEFAULT_PANTRY_MODEL" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("GEMINI_MODEL").and_return(nil)
      allow(ENV).to receive(:[]).with("GEMINI_PANTRY_MODEL").and_return(nil)

      menu_client = described_class.new(api_key: "key", profile: :menu)
      lite_client = described_class.new(api_key: "key", profile: :lite)

      expect(menu_client.model).to eq(described_class::DEFAULT_MENU_MODEL)
      expect(lite_client.model).to eq(described_class::DEFAULT_PANTRY_MODEL)
    end

    it "sends PANTRY_UPDATE_SCHEMA with inlineData audio part and parses transcript and changes" do
      fake_body = {
        candidates: [
          {
            content: {
              parts: [
                {
                  text: {
                    reply: "Entendido, anoté 1 kg de pechuga de pollo y que se acabó el aceite.",
                    transcript: "Compramos un kilo de pechuga de pollo y se acabó el aceite",
                    changes: [
                      {
                        ingredient_id: 7,
                        name: "Pechuga de pollo",
                        supermarket_section: "Carnicería",
                        pantry_staple: false,
                        stock_status: "in_stock",
                        stock_quantity: "1 kg"
                      }
                    ]
                  }.to_json
                }
              ]
            }
          }
        ]
      }.to_json

      fake_response = instance_double(Net::HTTPOK, body: fake_body, code: "200")
      allow(fake_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)

      captured_request = nil
      http_double = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:use_ssl=)
      allow(http_double).to receive(:open_timeout=)
      allow(http_double).to receive(:read_timeout=)
      allow(http_double).to receive(:request) do |req|
        captured_request = req
        fake_response
      end

      client = described_class.new(api_key: "test-gemini-key", profile: :lite)
      result = client.generate_pantry_update(
        system_instruction: "Pantry prompt",
        messages: [],
        audio_bytes: "fake-webm-bytes",
        audio_mime_type: "audio/webm"
      )

      sent_body = JSON.parse(captured_request.body)
      expect(captured_request.path).to include(described_class::DEFAULT_PANTRY_MODEL)
      parts = sent_body.dig("contents", -1, "parts")
      inline_part = parts.find { |p| p.key?("inlineData") }
      expect(inline_part.dig("inlineData", "mimeType")).to eq("audio/webm")
      expect(inline_part.dig("inlineData", "data")).to eq(Base64.strict_encode64("fake-webm-bytes"))

      expect(result[:transcript]).to include("pechuga de pollo")
      expect(result[:changes].size).to eq(1)
      expect(result[:changes].first["stock_status"]).to eq("in_stock")
    end
  end

  describe "#generate_with_tools" do
    it "sends functionDeclarations, preserves thoughtSignature in raw_model_content, and extracts usageMetadata" do
      fake_body = {
        candidates: [
          {
            content: {
              role: "model",
              parts: [
                {
                  functionCall: {
                    name: "get_pantry_inventory",
                    args: {}
                  },
                  thoughtSignature: "opaque-thought-sig-123"
                }
              ]
            }
          }
        ],
        usageMetadata: {
          promptTokenCount: 410,
          candidatesTokenCount: 55
        }
      }.to_json

      fake_response = instance_double(Net::HTTPOK, body: fake_body, code: "200")
      allow(fake_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)

      captured_request = nil
      http_double = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:use_ssl=)
      allow(http_double).to receive(:open_timeout=)
      allow(http_double).to receive(:read_timeout=)
      allow(http_double).to receive(:request) do |req|
        captured_request = req
        fake_response
      end

      client = described_class.new(api_key: "test-gemini-key", profile: :menu)
      result = client.generate_with_tools(
        system_instruction: "Agent system prompt",
        contents: [ { role: "user", parts: [ { text: "Planifica la semana" } ] } ],
        tool_declarations: [
          { name: "get_pantry_inventory", description: "Read pantry", parameters: { type: "OBJECT", properties: {} } }
        ]
      )

      sent_body = JSON.parse(captured_request.body)
      expect(sent_body.dig("tools", 0, "functionDeclarations", 0, "name")).to eq("get_pantry_inventory")
      expect(result[:model]).to eq(described_class::DEFAULT_MENU_MODEL)
      expect(result[:function_calls].size).to eq(1)
      expect(result[:function_calls].first[:name]).to eq("get_pantry_inventory")
      expect(result[:function_calls].first[:thought_signature]).to eq("opaque-thought-sig-123")
      expect(result[:raw_model_content].dig("parts", 0, "thoughtSignature")).to eq("opaque-thought-sig-123")
      expect(result[:usage]).to eq({ input_tokens: 410, output_tokens: 55 })
    end
  end

  describe "PANTRY_CHANGE_ITEM_SCHEMA" do
    it "requires item_type constrained to ingredient or ad_hoc" do
      item_type_schema = described_class::PANTRY_CHANGE_ITEM_SCHEMA.dig(:properties, :item_type)
      expect(described_class::PANTRY_CHANGE_ITEM_SCHEMA[:required]).to include("item_type")
      expect(item_type_schema[:enum]).to contain_exactly("ingredient", "ad_hoc")
    end
  end
end
