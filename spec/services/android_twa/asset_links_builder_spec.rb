require "rails_helper"

RSpec.describe AndroidTwa::AssetLinksBuilder do
  let(:valid_fp_1) { "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99" }
  let(:valid_fp_2) { "11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00" }

  describe "#build" do
    it "returns a valid Digital Asset Links statement with default package name" do
      result = described_class.new(package_name: nil, fingerprints: valid_fp_1).build

      expect(result).to eq([
        {
          relation: [ "delegate_permission/common.handle_all_urls" ],
          target: {
            namespace: "android_app",
            package_name: "com.dixongarcia.dailymeals",
            sha256_cert_fingerprints: [ valid_fp_1 ]
          }
        }
      ])
    end

    it "normalizes lowercase, trims whitespace, deduplicates, and supports multiple comma-separated fingerprints" do
      raw = "  #{valid_fp_1.downcase} , #{valid_fp_2}, #{valid_fp_1}  "
      result = described_class.new(package_name: "com.custom.app", fingerprints: raw).build

      expect(result.length).to eq(1)
      expect(result.first[:target][:package_name]).to eq("com.custom.app")
      expect(result.first[:target][:sha256_cert_fingerprints]).to eq([ valid_fp_1, valid_fp_2 ])
    end

    it "ignores malformed fingerprints and returns an empty array when none are valid" do
      result = described_class.new(package_name: nil, fingerprints: "not-a-fingerprint, AA:BB:CC").build

      expect(result).to eq([])
    end

    it "returns an empty array when fingerprints are blank" do
      expect(described_class.new(package_name: nil, fingerprints: "").build).to eq([])
      expect(described_class.new(package_name: nil, fingerprints: nil).build).to eq([])
    end
  end
end
