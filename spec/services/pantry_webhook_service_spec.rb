require "rails_helper"
require "base64"

RSpec.describe PantryWebhookService do
  include ActiveSupport::Testing::TimeHelpers

  let!(:chicken) do
    Ingredient.create!(
      name: "Pechuga de pollo",
      supermarket_section: "Carnicería",
      pantry_staple: false,
      stock_status: "out_of_stock"
    )
  end

  let!(:oil) do
    Ingredient.create!(
      name: "Aceite vegetal",
      supermarket_section: "Despensa",
      pantry_staple: true,
      stock_status: "in_stock",
      stock_updated_at: 3.days.ago
    )
  end

  describe "#process!" do
    context "in apply mode (default)" do
      it "updates existing ingredients and creates normalized new ingredients atomically from Spanish text" do
        travel_to Time.zone.local(2026, 12, 8, 11, 30, 0) do
          fake_client = instance_double(GeminiClient)
          expect(fake_client).to receive(:generate_pantry_update).with(
            hash_including(
              audio_bytes: nil,
              audio_mime_type: nil,
              messages: [ { role: "user", content: "Compré 1 kg de pollo, 4 plátanos y se acabó el aceite" } ]
            )
          ).and_return({
            reply: "Actualicé pechuga de pollo, plátano maduro y marqué el aceite como agotado.",
            transcript: nil,
            changes: [
              {
                "ingredient_id" => chicken.id,
                "name" => "Pechuga de pollo",
                "supermarket_section" => "Carnicería",
                "pantry_staple" => false,
                "stock_status" => "in_stock",
                "stock_quantity" => "1 kg"
              },
              {
                "ingredient_id" => oil.id,
                "name" => "Aceite vegetal",
                "supermarket_section" => "Despensa",
                "pantry_staple" => true,
                "stock_status" => "out_of_stock",
                "stock_quantity" => "1 botella"
              },
              {
                "ingredient_id" => nil,
                "name" => "Plátano maduro",
                "supermarket_section" => "Verdulería",
                "pantry_staple" => false,
                "stock_status" => "in_stock",
                "stock_quantity" => "4 unidades"
              }
            ]
          })

          service = described_class.new(gemini_client: fake_client)
          result = service.process!(text: "Compré 1 kg de pollo, 4 plátanos y se acabó el aceite")

          expect(result[:status]).to eq("applied")
          expect(result[:mode]).to eq("apply")
          expect(result[:transcript]).to be_nil
          expect(result[:applied_count]).to eq(3)
          expect(result[:changes].size).to eq(3)

          chicken.reload
          expect(chicken.stock_status).to eq("in_stock")
          expect(chicken.stock_quantity).to eq("1 kg")
          expect(chicken.stock_updated_at).to eq(Time.current)

          oil.reload
          expect(oil.stock_status).to eq("out_of_stock")
          expect(oil.stock_quantity).to be_nil

          plantain = Ingredient.find_by!(name: "Plátano maduro")
          expect(plantain.supermarket_section).to eq("Verdulería")
          expect(plantain.stock_status).to eq("in_stock")
          expect(plantain.stock_quantity).to eq("4 unidades")

          created_entry = result[:changes].find { |c| c[:name] == "Plátano maduro" }
          expect(created_entry[:created]).to be(true)
          expect(created_entry[:ingredient_id]).to eq(plantain.id)
        end
      end

      it "handles valid base64 audio, passes decoded bytes to Gemini, and returns transcript" do
        fake_client = instance_double(GeminiClient)
        raw_audio = "m4a-binary-audio-payload"
        encoded = Base64.strict_encode64(raw_audio)

        expect(fake_client).to receive(:generate_pantry_update).with(
          hash_including(audio_bytes: raw_audio, audio_mime_type: "audio/mp4")
        ).and_return({
          reply: "Listo, marqué pechuga de pollo como disponible.",
          transcript: "Compré un kilo de pechuga de pollo",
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

        service = described_class.new(gemini_client: fake_client)
        result = service.process!(
          audio_base64: encoded,
          audio_mime_type: "audio/m4a",
          mode: "apply"
        )

        expect(result[:status]).to eq("applied")
        expect(result[:transcript]).to eq("Compré un kilo de pechuga de pollo")
        expect(result[:applied_count]).to eq(1)
        expect(chicken.reload.stock_status).to eq("in_stock")
      end

      it "returns applied_count 0 cleanly when Gemini extracts no pantry changes" do
        fake_client = instance_double(GeminiClient)
        expect(fake_client).to receive(:generate_pantry_update).and_return({
          reply: "No detecté ingredientes para actualizar.",
          transcript: nil,
          changes: []
        })

        service = described_class.new(gemini_client: fake_client)
        result = service.process!(text: "Hola despensa")

        expect(result[:status]).to eq("applied")
        expect(result[:applied_count]).to eq(0)
        expect(result[:changes]).to eq([])
        expect(chicken.reload.stock_status).to eq("out_of_stock")
      end

      it "deduplicates duplicate ingredient changes in a single extraction" do
        fake_client = instance_double(GeminiClient)
        expect(fake_client).to receive(:generate_pantry_update).and_return({
          reply: "Actualicé pechuga de pollo.",
          transcript: nil,
          changes: [
            {
              "ingredient_id" => chicken.id,
              "name" => "Pechuga de pollo",
              "supermarket_section" => "Carnicería",
              "pantry_staple" => false,
              "stock_status" => "low",
              "stock_quantity" => "500 g"
            },
            {
              "ingredient_id" => chicken.id,
              "name" => "Pechuga de pollo",
              "supermarket_section" => "Carnicería",
              "pantry_staple" => false,
              "stock_status" => "in_stock",
              "stock_quantity" => "2 kg"
            }
          ]
        })

        service = described_class.new(gemini_client: fake_client)
        result = service.process!(text: "Compré 2 kg de pollo")

        expect(result[:applied_count]).to eq(1)
        expect(result[:changes].size).to eq(1)
        expect(chicken.reload.stock_status).to eq("in_stock")
        expect(chicken.stock_quantity).to eq("2 kg")
      end

      it "recovers cleanly when a concurrent request creates the same ingredient before apply" do
        existing_garlic = Ingredient.create!(
          name: "Ajo fresco",
          supermarket_section: "Verdulería",
          pantry_staple: false,
          stock_status: "out_of_stock"
        )
        allow(Ingredient).to receive(:find_or_create_normalized!).and_raise(ActiveRecord::RecordInvalid.new(Ingredient.new))

        applied = PantryCopilotService.new.apply_sanitized_changes!([
          {
            "ingredient_id" => nil,
            "name" => "Ajo fresco",
            "supermarket_section" => "Verdulería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 cabeza",
            "is_new" => true
          }
        ])

        expect(applied.size).to eq(1)
        expect(applied.first[:ingredient_id]).to eq(existing_garlic.id)
        expect(applied.first[:created]).to be(false)
        expect(existing_garlic.reload.stock_status).to eq("in_stock")
        expect(existing_garlic.stock_quantity).to eq("1 cabeza")
      end
    end

    context "in queue mode (HITL staging)" do
      it "stages pending_pantry_changes in an active pantry AiChatSession without mutating ingredients" do
        menu_session = AiChatSession.create!(title: "Menú semanal", mode: "menu")
        fake_client = instance_double(GeminiClient)
        expect(fake_client).to receive(:generate_pantry_update).and_return({
          reply: "Propongo marcar pechuga de pollo como disponible (1 kg).",
          transcript: "Compré un kilo de pollo",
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

        service = described_class.new(gemini_client: fake_client)
        result = service.process!(
          audio_bytes: "ogg-audio-bytes",
          audio_mime_type: "audio/ogg; codecs=opus",
          mode: "queue"
        )

        expect(result[:status]).to eq("queued")
        expect(result[:mode]).to eq("queue")
        expect(result[:review_url]).to eq("/ai_chat?mode=pantry")
        expect(result[:pending_count]).to eq(1)
        expect(result[:transcript]).to eq("Compré un kilo de pollo")

        pantry_session = AiChatSession.find(result[:session_id])
        expect(pantry_session.pantry_mode?).to be(true)
        expect(pantry_session.pending_pantry_changes.size).to eq(1)
        expect(pantry_session.ai_chat_messages.first.content).to eq("🎤 Compré un kilo de pollo")

        # Ingredients and menu session untouched
        expect(chicken.reload.stock_status).to eq("out_of_stock")
        expect(menu_session.reload.pending_pantry_changes).to eq([])
      end
    end

    context "validation and payload limits" do
      it "raises InvalidPayloadError when neither text nor audio is provided" do
        service = described_class.new(gemini_client: instance_double(GeminiClient))

        expect { service.process!(text: "   ") }.to raise_error(PantryWebhookService::InvalidPayloadError)
      end

      it "raises InvalidPayloadError for an unsupported mode" do
        service = described_class.new(gemini_client: instance_double(GeminiClient))

        expect {
          service.process!(text: "Compré pollo", mode: "destroy_all")
        }.to raise_error(PantryWebhookService::InvalidPayloadError)
      end

      it "raises PayloadTooLargeError when audio exceeds 2 MB without calling Gemini" do
        fake_client = instance_double(GeminiClient)
        expect(fake_client).not_to receive(:generate_pantry_update)

        service = described_class.new(gemini_client: fake_client)
        oversized = "a" * (PantryCopilotService::MAX_AUDIO_BYTES + 1)

        expect {
          service.process!(audio_bytes: oversized, audio_mime_type: "audio/mp4")
        }.to raise_error(PantryWebhookService::PayloadTooLargeError)

        expect {
          service.process!(audio_base64: Base64.strict_encode64(oversized), audio_mime_type: "audio/mp4")
        }.to raise_error(PantryWebhookService::PayloadTooLargeError)
      end

      it "raises UnsupportedMediaTypeError for unsupported audio MIME types without calling Gemini" do
        fake_client = instance_double(GeminiClient)
        expect(fake_client).not_to receive(:generate_pantry_update)

        service = described_class.new(gemini_client: fake_client)
        expect {
          service.process!(audio_bytes: "fake-pdf", audio_mime_type: "application/pdf")
        }.to raise_error(PantryWebhookService::UnsupportedMediaTypeError)
      end

      it "raises InvalidPayloadError for malformed base64 audio" do
        fake_client = instance_double(GeminiClient)
        expect(fake_client).not_to receive(:generate_pantry_update)

        service = described_class.new(gemini_client: fake_client)
        expect {
          service.process!(audio_base64: "%%%not-valid-base64%%%", audio_mime_type: "audio/mp4")
        }.to raise_error(PantryWebhookService::InvalidPayloadError)
      end
    end
  end
end
