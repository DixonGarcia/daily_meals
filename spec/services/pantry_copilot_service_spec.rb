require "rails_helper"

RSpec.describe PantryCopilotService do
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
  let!(:pantry_session) { AiChatSession.create!(title: "Despensa", mode: "pantry") }

  describe "#converse!" do
    it "persists pending_pantry_changes without mutating ingredients on text input" do
      fake_client = instance_double(GeminiClient)
      expect(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Propongo marcar pechuga de pollo como disponible (1 kg) y aceite vegetal como agotado.",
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
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      service.converse!(session: pantry_session, user_message: "Compré 1 kg de pollo y se acabó el aceite")

      pantry_session.reload
      expect(pantry_session.ai_chat_messages.pluck(:role, :content)).to eq([
        [ "user", "Compré 1 kg de pollo y se acabó el aceite" ],
        [ "assistant", "Propongo marcar pechuga de pollo como disponible (1 kg) y aceite vegetal como agotado." ]
      ])
      expect(pantry_session.pending_pantry_changes.size).to eq(2)
      # Strips stock_quantity for pantry_staple / out_of_stock
      oil_change = pantry_session.pending_pantry_changes.find { |c| c["ingredient_id"] == oil.id }
      expect(oil_change["stock_quantity"]).to be_nil
      # Ingredients NOT mutated before confirmation
      expect(chicken.reload.stock_status).to eq("out_of_stock")
      expect(oil.reload.stock_status).to eq("in_stock")
    end

    it "handles valid audio upload, prefixes transcript with mic emoji, and discards audio bytes" do
      fake_client = instance_double(GeminiClient)
      expect(fake_client).to receive(:generate_pantry_update).with(
        hash_including(audio_bytes: "webm-audio-data", audio_mime_type: "audio/webm")
      ).and_return({
        reply: "Listo, propongo agregar 4 plátanos maduros.",
        transcript: "Compramos cuatro plátanos maduros",
        changes: [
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

      audio = double("UploadedFile", size: 15, content_type: "audio/webm;codecs=opus", read: "webm-audio-data")
      allow(audio).to receive(:rewind)

      service = described_class.new(gemini_client: fake_client)
      service.converse!(session: pantry_session, audio_upload: audio)

      pantry_session.reload
      expect(pantry_session.ai_chat_messages.first.content).to eq("🎤 Compramos cuatro plátanos maduros")
      expect(pantry_session.pending_pantry_changes.first["is_new"]).to be(true)
    end

    it "rejects oversized (> 2 MB) or unsupported MIME audio without calling Gemini" do
      fake_client = instance_double(GeminiClient)
      expect(fake_client).not_to receive(:generate_pantry_update)

      oversized = double("OversizedAudio", size: 3.megabytes, content_type: "audio/webm")
      bad_mime = double("BadMime", size: 1024, content_type: "application/pdf")

      service = described_class.new(gemini_client: fake_client)
      expect {
        service.converse!(session: pantry_session, audio_upload: oversized)
      }.to raise_error(PantryCopilotService::InvalidAudioError)

      expect {
        service.converse!(session: pantry_session, audio_upload: bad_mime)
      }.to raise_error(PantryCopilotService::InvalidAudioError)
    end
  end

  describe "#apply_pending_changes!" do
    before do
      pantry_session.update!(
        pending_pantry_changes: [
          {
            "change_id" => "chg-0",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "previous_status" => "out_of_stock",
            "is_new" => false
          },
          {
            "change_id" => "chg-1",
            "ingredient_id" => nil,
            "name" => "Plátano maduro",
            "supermarket_section" => "Verdulería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "4 unidades",
            "previous_status" => "out_of_stock",
            "is_new" => true
          }
        ]
      )
    end

    it "atomically applies only selected changes, creates new ingredients, and clears pending_pantry_changes" do
      travel_to Time.zone.local(2026, 12, 4, 14, 0, 0) do
        count = described_class.new.apply_pending_changes!(
          session: pantry_session,
          selected_change_ids: [ "chg-1" ]
        )

        expect(count).to eq(1)
        expect(chicken.reload.stock_status).to eq("out_of_stock")
        plantain = Ingredient.find_by!(name: "Plátano maduro")
        expect(plantain.stock_status).to eq("in_stock")
        expect(plantain.stock_quantity).to eq("4 unidades")
        expect(plantain.stock_updated_at).to eq(Time.current)
        expect(pantry_session.reload.pending_pantry_changes).to eq([])
      end
    end

    it "raises InvalidSessionModeError when called on a menu-mode session" do
      menu_session = AiChatSession.create!(title: "Menú", mode: "menu")
      expect {
        described_class.new.apply_pending_changes!(session: menu_session)
      }.to raise_error(PantryCopilotService::InvalidSessionModeError)
    end

    it "skips non-Hash entries and invalid statuses before creating new ingredients, and truncates quantities > 120 chars" do
      long_qty = "a" * 150
      pantry_session.update!(
        pending_pantry_changes: [
          "corrupt-entry",
          {
            "change_id" => "chg-bad",
            "ingredient_id" => nil,
            "name" => "Ingrediente Fantasma",
            "supermarket_section" => "Otros",
            "pantry_staple" => false,
            "stock_status" => "invalid_status",
            "stock_quantity" => "1 kg"
          },
          {
            "change_id" => "chg-long",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => long_qty
          }
        ]
      )

      count = described_class.new.apply_pending_changes!(session: pantry_session)

      expect(count).to eq(1)
      expect(Ingredient.find_by(name: "Ingrediente Fantasma")).to be_nil
      expect(chicken.reload.stock_quantity.length).to eq(120)
    end
  end

  describe "#discard_pending_changes!" do
    it "clears pending_pantry_changes without touching ingredients" do
      pantry_session.update!(
        pending_pantry_changes: [
          { "change_id" => "chg-0", "ingredient_id" => chicken.id, "name" => "Pechuga de pollo", "stock_status" => "in_stock" }
        ]
      )

      described_class.new.discard_pending_changes!(session: pantry_session)

      expect(pantry_session.reload.pending_pantry_changes).to eq([])
      expect(chicken.reload.stock_status).to eq("out_of_stock")
    end

    it "raises InvalidSessionModeError when called on a menu-mode session" do
      menu_session = AiChatSession.create!(title: "Menú", mode: "menu")
      expect {
        described_class.new.discard_pending_changes!(session: menu_session)
      }.to raise_error(PantryCopilotService::InvalidSessionModeError)
    end
  end

  describe "ad-hoc pantry items & leftovers dual classification" do
    let!(:existing_leftover) do
      PantryItem.create!(
        name: "Sobras de pasta",
        stock_status: "in_stock",
        stock_quantity: "2 porciones",
        stock_updated_at: 2.days.ago
      )
    end

    it "injects EXISTING_AD_HOC_ITEMS into the prompt and stages ad_hoc changes without polluting Ingredient" do
      fake_client = instance_double(GeminiClient)
      expect(fake_client).to receive(:generate_pantry_update).with(
        hash_including(system_instruction: include("EXISTING_AD_HOC_ITEMS", "Sobras de pasta", "ad_hoc"))
      ).and_return({
        reply: "Propongo anotar la salsa preparada en sobras/nevera y marcar las sobras de pasta como agotadas.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ad_hoc",
            "pantry_item_id" => nil,
            "ingredient_id" => nil,
            "name" => "Salsa boloñesa preparada",
            "supermarket_section" => "Otros",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 envase"
          },
          {
            "item_type" => "ad_hoc",
            "pantry_item_id" => existing_leftover.id,
            "ingredient_id" => nil,
            "name" => "Sobras de pasta",
            "supermarket_section" => "Otros",
            "pantry_staple" => false,
            "stock_status" => "out_of_stock",
            "stock_quantity" => nil
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      service.converse!(session: pantry_session, user_message: "Quedó 1 envase de salsa boloñesa preparada y se acabaron las sobras de pasta")

      pantry_session.reload
      expect(pantry_session.pending_pantry_changes.size).to eq(2)

      new_sauce = pantry_session.pending_pantry_changes.find { |c| c["name"] == "Salsa boloñesa preparada" }
      expect(new_sauce["item_type"]).to eq("ad_hoc")
      expect(new_sauce["pantry_item_id"]).to be_nil
      expect(new_sauce["ingredient_id"]).to be_nil
      expect(new_sauce["is_new"]).to be(true)

      pasta_change = pantry_session.pending_pantry_changes.find { |c| c["pantry_item_id"] == existing_leftover.id }
      expect(pasta_change["item_type"]).to eq("ad_hoc")
      expect(pasta_change["previous_status"]).to eq("in_stock")
      expect(pasta_change["is_new"]).to be(false)

      expect {
        count = service.apply_pending_changes!(session: pantry_session)
        expect(count).to eq(2)
      }.to change(PantryItem, :count).by(1).and change(Ingredient, :count).by(0)

      sauce = PantryItem.find_by!(name: "Salsa boloñesa preparada")
      expect(sauce.stock_status).to eq("in_stock")
      expect(sauce.stock_quantity).to eq("1 envase")
      expect(existing_leftover.reload.stock_status).to eq("out_of_stock")
      expect(existing_leftover.stock_quantity).to be_nil
    end

    it "applies ad-hoc items via apply_sanitized_changes! for webhook mode without creating Ingredient records" do
      service = described_class.new
      applied = nil

      expect {
        applied = service.apply_sanitized_changes!([
          {
            "item_type" => "ad_hoc",
            "pantry_item_id" => nil,
            "ingredient_id" => nil,
            "name" => "Arroz cocido de ayer",
            "stock_status" => "in_stock",
            "stock_quantity" => "2 tazas"
          }
        ])
      }.to change(PantryItem, :count).by(1).and change(Ingredient, :count).by(0)

      expect(applied.size).to eq(1)
      expect(applied.first[:item_type]).to eq("ad_hoc")
      expect(applied.first[:pantry_item_id]).to be_present
      expect(applied.first[:ingredient_id]).to be_nil
      expect(applied.first[:created]).to be(true)
    end

    it "routes an explicit pantry_item_id match to ad_hoc even if item_type is misclassified and skips malformed entries" do
      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Actualizo las sobras de pasta.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "pantry_item_id" => existing_leftover.id,
            "ingredient_id" => nil,
            "name" => "Sobras de pasta",
            "supermarket_section" => "Otros",
            "pantry_staple" => false,
            "stock_status" => "low",
            "stock_quantity" => "1 porción"
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      extraction = service.extract_pantry_update(user_message: "Queda 1 porción de sobras de pasta")

      expect(extraction[:changes].size).to eq(1)
      expect(extraction[:changes].first["item_type"]).to eq("ad_hoc")
      expect(extraction[:changes].first["pantry_item_id"]).to eq(existing_leftover.id)

      expect {
        applied = service.apply_sanitized_changes!([
          { "item_type" => "ad_hoc", "pantry_item_id" => nil, "name" => "   ", "stock_status" => "in_stock" },
          extraction[:changes].first
        ])
        expect(applied.size).to eq(1)
        expect(applied.first[:pantry_item_id]).to eq(existing_leftover.id)
      }.to change(Ingredient, :count).by(0)
      expect(existing_leftover.reload.stock_status).to eq("low")
    end
  end

  describe "auto-apply and 1-tap undo" do
    let!(:plantain) do
      Ingredient.create!(
        name: "Plátano maduro",
        supermarket_section: "Verdulería",
        pantry_staple: false,
        stock_status: "low",
        stock_quantity: "2 unidades",
        stock_updated_at: Time.zone.local(2026, 12, 2, 10, 0, 0)
      )
    end

    it "auto-applies high-confidence existing catalog ingredients, snapshots prior state, and keeps new/low/ad_hoc items pending" do
      travel_to Time.zone.local(2026, 12, 9, 14, 0, 0) do
        fake_client = instance_double(GeminiClient)
        expect(fake_client).to receive(:generate_pantry_update).and_return({
          reply: "Apliqué pollo y plátano; confirma el aguacate y las sobras.",
          transcript: nil,
          changes: [
            {
              "item_type" => "ingredient",
              "ingredient_id" => chicken.id,
              "name" => "Pechuga de pollo",
              "supermarket_section" => "Carnicería",
              "pantry_staple" => false,
              "stock_status" => "in_stock",
              "stock_quantity" => "1 kg",
              "confidence" => "high"
            },
            {
              "item_type" => "ingredient",
              "ingredient_id" => plantain.id,
              "name" => "Plátano maduro",
              "supermarket_section" => "Verdulería",
              "pantry_staple" => false,
              "stock_status" => "in_stock",
              "stock_quantity" => "5 unidades",
              "confidence" => "high"
            },
            {
              "item_type" => "ingredient",
              "ingredient_id" => oil.id,
              "name" => "Aceite vegetal",
              "supermarket_section" => "Despensa",
              "pantry_staple" => true,
              "stock_status" => "low",
              "stock_quantity" => nil,
              "confidence" => "low"
            },
            {
              "item_type" => "ingredient",
              "ingredient_id" => nil,
              "name" => "Aguacate criollo",
              "supermarket_section" => "Verdulería",
              "pantry_staple" => false,
              "stock_status" => "in_stock",
              "stock_quantity" => "2 unidades",
              "confidence" => "high"
            },
            {
              "item_type" => "ad_hoc",
              "pantry_item_id" => nil,
              "ingredient_id" => nil,
              "name" => "Sobras de carne",
              "supermarket_section" => "Otros",
              "pantry_staple" => false,
              "stock_status" => "in_stock",
              "stock_quantity" => "1 tupper",
              "confidence" => "high"
            }
          ]
        })

        service = described_class.new(gemini_client: fake_client)
        assistant_message = service.converse!(session: pantry_session, user_message: "Compré pollo, plátano, aguacate y hay sobras")

        expect(chicken.reload.stock_status).to eq("in_stock")
        expect(chicken.stock_quantity).to eq("1 kg")
        expect(plantain.reload.stock_status).to eq("in_stock")
        expect(plantain.stock_quantity).to eq("5 unidades")

        # Low-confidence, new catalog ingredient, and ad-hoc stay untouched and pending
        expect(oil.reload.stock_status).to eq("in_stock")
        expect(Ingredient.find_by(name: "Aguacate criollo")).to be_nil
        expect(PantryItem.find_by(name: "Sobras de carne")).to be_nil

        pending_names = pantry_session.reload.pending_pantry_changes.map { |c| c["name"] }
        expect(pending_names).to contain_exactly("Aceite vegetal", "Aguacate criollo", "Sobras de carne")

        batch = assistant_message.reload.pantry_applied_batch
        expect(batch["items"].size).to eq(2)
        plantain_snap = batch["items"].find { |i| i["ingredient_id"] == plantain.id }
        expect(plantain_snap["before"]["stock_status"]).to eq("low")
        expect(plantain_snap["before"]["stock_quantity"]).to eq("2 unidades")
        expect(Time.zone.parse(plantain_snap["before"]["stock_updated_at"])).to eq(Time.zone.local(2026, 12, 2, 10, 0, 0))
        expect(plantain_snap["after"]["stock_status"]).to eq("in_stock")
        expect(plantain_snap["after"]["stock_quantity"]).to eq("5 unidades")
      end
    end

    it "never auto-applies when ingredient_id is hallucinated or when pantry_auto_apply_enabled is false" do
      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Propongo actualizar pollo.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => 999_999,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      msg1 = service.converse!(session: pantry_session, user_message: "Tengo pollo")
      expect(chicken.reload.stock_status).to eq("out_of_stock")
      expect(msg1.pantry_applied_batch?).to be(false)
      expect(pantry_session.reload.pending_pantry_changes.size).to eq(1)

      HouseholdSetting.current.update!(pantry_auto_apply_enabled: false)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Propongo actualizar pollo.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          }
        ]
      })

      msg2 = service.converse!(session: pantry_session, user_message: "Tengo 1 kg de pollo")
      expect(chicken.reload.stock_status).to eq("out_of_stock")
      expect(msg2.pantry_applied_batch?).to be(false)
    end

    it "restores exact stock_status, stock_quantity, and stock_updated_at on #undo_applied_batch! and guards against double undo" do
      original_plantain_time = plantain.stock_updated_at

      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Actualicé pollo y plátano.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          },
          {
            "item_type" => "ingredient",
            "ingredient_id" => plantain.id,
            "name" => "Plátano maduro",
            "supermarket_section" => "Verdulería",
            "pantry_staple" => false,
            "stock_status" => "out_of_stock",
            "stock_quantity" => nil,
            "confidence" => "high"
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      assistant_message = service.converse!(session: pantry_session, user_message: "Compré pollo y se acabó el plátano")

      result = service.undo_applied_batch!(session: pantry_session, message_id: assistant_message.id)
      expect(result[:status]).to eq(:undone)
      expect(result[:restored_count]).to eq(2)
      expect(result[:skipped_names]).to eq([])

      expect(chicken.reload.stock_status).to eq("out_of_stock")
      expect(chicken.stock_quantity).to be_nil
      expect(chicken.stock_updated_at).to be_nil

      expect(plantain.reload.stock_status).to eq("low")
      expect(plantain.stock_quantity).to eq("2 unidades")
      expect(plantain.stock_updated_at).to be_within(0.001.seconds).of(original_plantain_time)

      expect(assistant_message.reload.pantry_batch_undone?).to be(true)

      second_result = service.undo_applied_batch!(session: pantry_session, message_id: assistant_message.id)
      expect(second_result[:status]).to eq(:already_undone)
      expect(second_result[:restored_count]).to eq(0)
    end

    it "skips manually modified ingredients during #undo_applied_batch! and restores untouched ones (:partial)" do
      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Actualicé pollo y plátano.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          },
          {
            "item_type" => "ingredient",
            "ingredient_id" => plantain.id,
            "name" => "Plátano maduro",
            "supermarket_section" => "Verdulería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "4 unidades",
            "confidence" => "high"
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      assistant_message = service.converse!(session: pantry_session, user_message: "Compré pollo y plátanos")

      # User manually modifies chicken after auto-apply
      travel 5.minutes do
        chicken.update_stock!(status: "low", quantity: "300g")
      end

      result = service.undo_applied_batch!(session: pantry_session, message_id: assistant_message.id)
      expect(result[:status]).to eq(:partial)
      expect(result[:restored_count]).to eq(1)
      expect(result[:skipped_names]).to eq([ "Pechuga de pollo" ])

      # Chicken kept the manual edit; plantain was restored
      expect(chicken.reload.stock_status).to eq("low")
      expect(chicken.stock_quantity).to eq("300g")
      expect(plantain.reload.stock_status).to eq("low")
      expect(plantain.stock_quantity).to eq("2 unidades")
    end

    it "never auto-applies when ingredient_id is omitted even if name matches an existing ingredient" do
      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Confirma si es el mismo pollo.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => nil,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      msg = service.converse!(session: pantry_session, user_message: "Hay pollo")

      expect(chicken.reload.stock_status).to eq("out_of_stock")
      expect(msg.pantry_applied_batch?).to be(false)
      expect(pantry_session.reload.pending_pantry_changes.size).to eq(1)
      expect(pantry_session.pending_pantry_changes.first["confidence"]).to eq("low")
    end

    it "deduplicates same-turn conflicting entries for the same ingredient before auto-applying" do
      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Confirma el pollo.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          },
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "low",
            "stock_quantity" => "300 g",
            "confidence" => "low"
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      msg = service.converse!(session: pantry_session, user_message: "Creo que queda poco pollo")

      expect(chicken.reload.stock_status).to eq("out_of_stock")
      expect(msg.pantry_applied_batch?).to be(false)
      expect(pantry_session.reload.pending_pantry_changes.size).to eq(1)
      expect(pantry_session.pending_pantry_changes.first["stock_status"]).to eq("low")
    end

    it "returns :conflict when every item in a batch was manually modified and :not_found for unknown message" do
      fake_client = instance_double(GeminiClient)
      allow(fake_client).to receive(:generate_pantry_update).and_return({
        reply: "Actualicé tu pollo.",
        transcript: nil,
        changes: [
          {
            "item_type" => "ingredient",
            "ingredient_id" => chicken.id,
            "name" => "Pechuga de pollo",
            "supermarket_section" => "Carnicería",
            "pantry_staple" => false,
            "stock_status" => "in_stock",
            "stock_quantity" => "1 kg",
            "confidence" => "high"
          }
        ]
      })

      service = described_class.new(gemini_client: fake_client)
      assistant_message = service.converse!(session: pantry_session, user_message: "Compré pollo")

      travel 5.minutes do
        chicken.update_stock!(status: "low", quantity: "250 g")
      end

      conflict_result = service.undo_applied_batch!(session: pantry_session, message_id: assistant_message.id)
      expect(conflict_result[:status]).to eq(:conflict)
      expect(conflict_result[:restored_count]).to eq(0)
      expect(conflict_result[:skipped_names]).to eq([ "Pechuga de pollo" ])
      expect(assistant_message.reload.pantry_batch_undo_status).to eq(:conflict)
      expect(chicken.reload.stock_status).to eq("low")

      missing_result = service.undo_applied_batch!(session: pantry_session, message_id: 999_999)
      expect(missing_result[:status]).to eq(:not_found)
    end

    it "raises InvalidSessionModeError when #undo_applied_batch! is called on a menu-mode session" do
      menu_session = AiChatSession.create!(title: "Menú", mode: "menu")
      expect {
        described_class.new.undo_applied_batch!(session: menu_session, message_id: 1)
      }.to raise_error(PantryCopilotService::InvalidSessionModeError)
    end
  end
end
