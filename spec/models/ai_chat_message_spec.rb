require 'rails_helper'

RSpec.describe AiChatMessage, type: :model do
  let(:chat_session) { AiChatSession.create!(title: "Plan Semanal") }

  describe "associations" do
    it "belongs to ai_chat_session" do
      association = described_class.reflect_on_association(:ai_chat_session)
      expect(association.macro).to eq(:belongs_to)
    end
  end

  describe "validations" do
    it "is valid with a valid role and content" do
      message = described_class.new(ai_chat_session: chat_session, role: "user", content: "Hola Gemini")
      expect(message).to be_valid
    end

    it "is invalid with an unsupported role" do
      message = described_class.new(ai_chat_session: chat_session, role: "system", content: "Hola")
      expect(message).not_to be_valid
    end

    it "is invalid without content" do
      message = described_class.new(ai_chat_session: chat_session, role: "assistant", content: "")
      expect(message).not_to be_valid
    end
  end

  describe "pantry_applied_batch helpers" do
    it "distinguishes empty, undoable, and undone pantry batches" do
      empty_msg = described_class.create!(ai_chat_session: chat_session, role: "assistant", content: "Sin cambios")
      expect(empty_msg.pantry_applied_batch?).to be(false)
      expect(empty_msg.pantry_batch_undoable?).to be(false)
      expect(empty_msg.pantry_batch_undone?).to be(false)
      expect(empty_msg.pantry_applied_items).to eq([])

      applied_msg = described_class.create!(
        ai_chat_session: chat_session,
        role: "assistant",
        content: "Actualizado",
        pantry_applied_batch: {
          "applied_at" => Time.current.iso8601(6),
          "undone_at" => nil,
          "items" => [ { "ingredient_id" => 1, "name" => "Pollo" } ]
        }
      )
      expect(applied_msg.pantry_applied_batch?).to be(true)
      expect(applied_msg.pantry_batch_undoable?).to be(true)
      expect(applied_msg.pantry_batch_undone?).to be(false)
      expect(applied_msg.pantry_applied_items.size).to eq(1)

      applied_msg.update!(pantry_applied_batch: applied_msg.pantry_applied_batch.merge("undone_at" => Time.current.iso8601(6)))
      expect(applied_msg.pantry_batch_undoable?).to be(false)
      expect(applied_msg.pantry_batch_undone?).to be(true)
    end
  end
end
