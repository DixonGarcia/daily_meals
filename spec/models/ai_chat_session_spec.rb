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
    it "is valid with a title, valid status, and valid phase" do
      session = described_class.new(title: "Plan Semanal - Nov", status: "active", phase: "discussing")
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

    it "is invalid with an unknown phase" do
      session = described_class.new(title: "Plan Semanal", status: "active", phase: "invalid_phase")
      expect(session).not_to be_valid
    end
  end

  describe "status and phase predicates" do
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

    it "defaults to discussing phase and reports discussing? / proposed?" do
      session = described_class.new(title: "Plan")
      expect(session.discussing?).to be true
      expect(session.proposed?).to be false

      session.phase = "proposed"
      expect(session.discussing?).to be false
      expect(session.proposed?).to be true
    end
  end

  describe "#effective_parameters" do
    it "normalizes legacy days_scope 'none' to 'weekdays'" do
      session = described_class.new(
        title: "Legacy",
        parameters: { "days_scope" => "none", "include_lunch" => true }
      )
      expect(session.effective_parameters["days_scope"]).to eq("weekdays")
      expect(session.effective_parameters["include_lunch"]).to be true
    end
  end
end
