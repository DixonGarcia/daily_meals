require "rails_helper"

RSpec.describe OwnerSession, type: :model do
  let(:password) { "test-owner-password-2026" }
  let(:now) { Time.utc(2026, 12, 19, 12, 0, 0) }

  describe ".valid_password?" do
    it "returns true when submitted password matches expected password" do
      expect(described_class.valid_password?(password, expected_password: password)).to be(true)
    end

    it "returns false when submitted password does not match" do
      expect(described_class.valid_password?("wrong-password", expected_password: password)).to be(false)
    end

    it "fails closed when expected password is blank" do
      expect(described_class.valid_password?("", expected_password: "")).to be(false)
      expect(described_class.valid_password?("anything", expected_password: "")).to be(false)
      expect(described_class.valid_password?("anything", expected_password: nil)).to be(false)
    end
  end

  describe ".issue" do
    it "builds a valid rolling session with a 365-day TTL and structured cookie payload" do
      session = described_class.issue(expected_password: password, now: now)

      expect(session.issued_at).to eq(now)
      expect(session.expires_at).to eq(now + 365.days)
      expect(session.legacy?).to be(false)
      expect(session.expired?(now: now)).to be(false)
      expect(session.needs_renewal?(now: now)).to be(false)
      expect(session.to_cookie_payload).to eq(
        "digest" => Digest::SHA256.hexdigest(password),
        "issued_at" => now.to_i
      )
    end

    it "raises ArgumentError when expected_password is blank" do
      expect {
        described_class.issue(expected_password: "", now: now)
      }.to raise_error(ArgumentError)
    end
  end

  describe ".from_cookie_payload" do
    let(:valid_payload) do
      {
        "digest" => Digest::SHA256.hexdigest(password),
        "issued_at" => now.to_i
      }
    end

    it "returns a valid OwnerSession for an unexpired structured payload" do
      session = described_class.from_cookie_payload(
        valid_payload,
        expected_password: password,
        now: now + 100.days
      )

      expect(session).to be_a(described_class)
      expect(session.issued_at).to eq(now)
      expect(session.expires_at).to eq(now + 365.days)
      expect(session.legacy?).to be(false)
      expect(session.needs_renewal?(now: now + 100.days)).to be(false)
    end

    it "returns nil when expected_password is blank (fail-closed)" do
      session = described_class.from_cookie_payload(valid_payload, expected_password: "", now: now)
      expect(session).to be_nil
    end

    it "returns nil when the password digest does not match" do
      session = described_class.from_cookie_payload(
        valid_payload,
        expected_password: "rotated-password",
        now: now
      )
      expect(session).to be_nil
    end

    it "returns nil when the session has expired (>= 365 days old)" do
      expect(
        described_class.from_cookie_payload(valid_payload, expected_password: password, now: now + 365.days)
      ).to be_nil

      expect(
        described_class.from_cookie_payload(valid_payload, expected_password: password, now: now + 400.days)
      ).to be_nil
    end

    it "returns nil for nil, blank, or malformed payloads" do
      [
        nil,
        "",
        [],
        {},
        { "digest" => Digest::SHA256.hexdigest(password) },
        { "digest" => Digest::SHA256.hexdigest(password), "issued_at" => "not-an-int" },
        { "digest" => Digest::SHA256.hexdigest(password), "issued_at" => 0 },
        { "digest" => Digest::SHA256.hexdigest(password), "issued_at" => -10 }
      ].each do |bad_payload|
        expect(
          described_class.from_cookie_payload(bad_payload, expected_password: password, now: now)
        ).to be_nil
      end
    end

    it "accepts a valid legacy plain-digest String payload and marks it for immediate renewal" do
      legacy_payload = Digest::SHA256.hexdigest(password)
      session = described_class.from_cookie_payload(legacy_payload, expected_password: password, now: now)

      expect(session).to be_a(described_class)
      expect(session.legacy?).to be(true)
      expect(session.needs_renewal?(now: now)).to be(true)
    end

    it "rejects an invalid legacy plain-digest String payload" do
      session = described_class.from_cookie_payload("invalid-digest", expected_password: password, now: now)
      expect(session).to be_nil
    end
  end

  describe "#needs_renewal?" do
    let(:session) { described_class.issue(expected_password: password, now: now) }

    it "returns false when 30 or more days remain" do
      expect(session.needs_renewal?(now: now)).to be(false)
      expect(session.needs_renewal?(now: now + 300.days)).to be(false)
      expect(session.needs_renewal?(now: now + 335.days)).to be(false)
    end

    it "returns true when fewer than 30 days remain" do
      expect(session.needs_renewal?(now: now + 335.days + 1.second)).to be(true)
      expect(session.needs_renewal?(now: now + 340.days)).to be(true)
      expect(session.needs_renewal?(now: now + 364.days)).to be(true)
    end
  end
end
