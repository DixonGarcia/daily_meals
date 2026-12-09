require "rails_helper"

RSpec.describe "Digital Asset Links (/.well-known/assetlinks.json)", type: :request, unauthenticated: true do
  let(:valid_fp) { "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99" }

  around do |example|
    original_pkg = ENV["ANDROID_TWA_PACKAGE_NAME"]
    original_fps = ENV["ANDROID_TWA_SHA256_FINGERPRINTS"]
    example.run
  ensure
    ENV["ANDROID_TWA_PACKAGE_NAME"] = original_pkg
    ENV["ANDROID_TWA_SHA256_FINGERPRINTS"] = original_fps
  end

  describe "GET /.well-known/assetlinks.json" do
    it "serves public JSON with configured package name and SHA-256 fingerprints without requiring authentication" do
      ENV["ANDROID_TWA_PACKAGE_NAME"] = "com.dixongarcia.dailymeals"
      ENV["ANDROID_TWA_SHA256_FINGERPRINTS"] = valid_fp.downcase

      get "/.well-known/assetlinks.json"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/json")
      expect(response.headers["Cache-Control"]).to include("public")
      expect(response.headers["Set-Cookie"]).to be_nil

      payload = JSON.parse(response.body)
      expect(payload).to eq([
        {
          "relation" => [ "delegate_permission/common.handle_all_urls" ],
          "target" => {
            "namespace" => "android_app",
            "package_name" => "com.dixongarcia.dailymeals",
            "sha256_cert_fingerprints" => [ valid_fp ]
          }
        }
      ])
    end

    it "returns an empty JSON array when ANDROID_TWA_SHA256_FINGERPRINTS is not configured" do
      ENV.delete("ANDROID_TWA_PACKAGE_NAME")
      ENV.delete("ANDROID_TWA_SHA256_FINGERPRINTS")

      get "/.well-known/assetlinks.json"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/json")
      expect(JSON.parse(response.body)).to eq([])
    end
  end
end
