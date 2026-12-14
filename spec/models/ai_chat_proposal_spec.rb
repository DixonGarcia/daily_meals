require "rails_helper"

RSpec.describe AiChatProposal, type: :model do
  let(:chat_session) { AiChatSession.create!(title: "Plan semanal", mode: "menu") }
  let(:assistant_message) { chat_session.ai_chat_messages.create!(role: "assistant", content: "Propuesta lista.") }

  describe "associations" do
    it "belongs to ai_chat_session" do
      assoc = described_class.reflect_on_association(:ai_chat_session)
      expect(assoc.macro).to eq(:belongs_to)
    end

    it "optionally belongs to ai_chat_message" do
      assoc = described_class.reflect_on_association(:ai_chat_message)
      expect(assoc.macro).to eq(:belongs_to)
      expect(assoc.options[:optional]).to be true
    end
  end

  describe "validations and single-active-proposal constraint" do
    it "validates status inclusion" do
      proposal = described_class.new(ai_chat_session: chat_session, status: "invalid")
      expect(proposal).not_to be_valid
      expect(proposal.errors[:status]).to be_present
    end

    it "enforces at most one active proposal per chat session at the database level" do
      described_class.create!(ai_chat_session: chat_session, ai_chat_message: assistant_message, status: "active")

      expect {
        described_class.create!(ai_chat_session: chat_session, ai_chat_message: assistant_message, status: "active")
      }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "allows multiple historical proposals alongside one active proposal" do
      p1 = described_class.create!(ai_chat_session: chat_session, status: "applied", applied_summary: "Aplicado: 1 cambio")
      p2 = described_class.create!(ai_chat_session: chat_session, status: "superseded")
      p3 = described_class.create!(ai_chat_session: chat_session, status: "discarded")
      p4 = described_class.create!(ai_chat_session: chat_session, status: "active")

      expect(chat_session.active_proposal).to eq(p4)
      expect(chat_session.ai_chat_proposals.historical).to contain_exactly(p1, p2, p3)
    end
  end

  describe "query helpers and history summary" do
    it "reports positive status predicates accurately" do
      active = described_class.create!(
        ai_chat_session: chat_session,
        status: "active",
        proposed_changes: [ { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner" } ],
        proposed_dishes: [ { "id" => "new_1", "name" => "Tacos" } ]
      )

      expect(active.active?).to be true
      expect(active.historical?).to be false
      expect(active.changes?).to be true
      expect(active.new_dishes?).to be true
      expect(active.next_new_dish_id).to eq("new_2")
    end

    it "returns localized one-line history summaries for applied, superseded, and discarded statuses" do
      applied = described_class.new(ai_chat_session: chat_session, status: "applied", applied_summary: "Aplicado: 2 cambios (Mar 15 dic · Cena)")
      superseded = described_class.new(ai_chat_session: chat_session, status: "superseded")
      discarded = described_class.new(ai_chat_session: chat_session, status: "discarded")

      expect(applied.history_summary_line).to eq("Aplicado: 2 cambios (Mar 15 dic · Cena)")
      expect(superseded.history_summary_line).to eq(I18n.t("ai_chat_sessions.proposals.superseded_summary"))
      expect(discarded.history_summary_line).to eq(I18n.t("ai_chat_sessions.proposals.discarded_summary"))
    end

    it "counts selected changes defaulting missing selected flags to true" do
      proposal = described_class.new(
        ai_chat_session: chat_session,
        status: "active",
        proposed_changes: [
          { "change_id" => "chg-2026-12-15-lunch", "date" => "2026-12-15", "slot" => "lunch" },
          { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner", "selected" => false },
          { "change_id" => "chg-2026-12-16-lunch", "date" => "2026-12-16", "slot" => "lunch", "selected" => true }
        ]
      )

      expect(proposal.selected_changes_count).to eq(2)
    end
  end
end
