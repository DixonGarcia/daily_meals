require 'rails_helper'

RSpec.describe AiChatSession, type: :model do
  describe "associations" do
    it "has many ai_chat_messages with dependent destroy" do
      association = described_class.reflect_on_association(:ai_chat_messages)
      expect(association.macro).to eq(:has_many)
      expect(association.options[:dependent]).to eq(:destroy)
    end
  end

  describe "validations" do
    it "is valid with a title and valid status" do
      session = described_class.new(title: "Plan Semanal - Nov", status: "active")
      expect(session).to be_valid
    end

    it "is invalid without a title" do
      session = described_class.new(title: "", status: "active")
      expect(session).not_to be_valid
    end

    it "is invalid with an unknown status" do
      session = described_class.new(title: "Plan Semanal", status: "archived")
      expect(session).not_to be_valid
    end
  end

  describe "status and staging predicates" do
    it "returns true for active? when status is active" do
      session = described_class.new(title: "Plan", status: "active")
      expect(session.active?).to be true
      expect(session.applied?).to be false
    end

    it "returns true for applied? when status is applied" do
      session = described_class.new(title: "Plan", status: "applied")
      expect(session.applied?).to be true
      expect(session.active?).to be false
    end

    it "reports staged_plan? when proposed_changes or proposed_plan is present" do
      session = described_class.new(title: "Plan")
      expect(session.staged_plan?).to be false

      session.proposed_changes = [ { "change_id" => "chg-2026-12-15-dinner", "date" => "2026-12-15", "slot" => "dinner" } ]
      expect(session.staged_plan?).to be true

      session.proposed_changes = []
      session.proposed_plan = [ { "day" => "Monday", "lunch_dish_id" => 1 } ]
      expect(session.staged_plan?).to be true
    end
  end

  describe "mode isolation and pending pantry changes" do
    it "validates mode inclusion and provides menu_mode / pantry_mode scopes and predicates" do
      menu = described_class.create!(title: "Menú")
      pantry = described_class.create!(
        title: "Despensa",
        mode: "pantry",
        pending_pantry_changes: [ { "change_id" => "chg-0", "name" => "Pollo", "stock_status" => "in_stock" } ]
      )
      invalid = described_class.new(title: "Invalid", mode: "unknown")

      expect(invalid).not_to be_valid
      expect(menu.menu_mode?).to be true
      expect(menu.pantry_mode?).to be false
      expect(menu.pending_pantry_changes?).to be false

      expect(pantry.pantry_mode?).to be true
      expect(pantry.menu_mode?).to be false
      expect(pantry.pending_pantry_changes?).to be true

      expect(described_class.menu_mode).to eq([ menu ])
      expect(described_class.pantry_mode).to eq([ pantry ])
    end
  end
end
