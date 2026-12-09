# Builds Google Digital Asset Links statements for Android Trusted Web Activity (TWA) verification.
# Reads the target Android package name and SHA-256 signing certificate fingerprints from environment
# variables (or explicit constructor arguments) and filters strictly for valid 32-byte colon-separated hex.
module AndroidTwa
  class AssetLinksBuilder
    # Default Android application ID for the DailyMeals TWA wrapper.
    DEFAULT_PACKAGE_NAME = "com.dixongarcia.dailymeals".freeze

    # Relation string required by Chrome TWA domain verification.
    DELEGATE_PERMISSION = "delegate_permission/common.handle_all_urls".freeze

    # Canonical SHA-256 certificate fingerprint format (32 uppercase hex octets separated by colons).
    SHA256_FINGERPRINT_PATTERN = /\A(?:[0-9A-F]{2}:){31}[0-9A-F]{2}\z/

    # Initializes the builder with optional overrides for package name and fingerprints.
    #
    # @param package_name [String, nil] Android package ID (defaults to ENV["ANDROID_TWA_PACKAGE_NAME"]).
    # @param fingerprints [String, Array<String>, nil] Raw comma/whitespace-separated SHA-256 fingerprints
    #   (defaults to ENV["ANDROID_TWA_SHA256_FINGERPRINTS"]).
    def initialize(
      package_name: ENV["ANDROID_TWA_PACKAGE_NAME"],
      fingerprints: ENV["ANDROID_TWA_SHA256_FINGERPRINTS"]
    )
      @package_name = package_name.to_s.strip
      @raw_fingerprints = fingerprints
    end

    # Builds the Digital Asset Links JSON array.
    # Fails closed by returning an empty array when no valid SHA-256 fingerprints are configured.
    #
    # @return [Array<Hash>] Digital Asset Links statement list ready for JSON serialization.
    def build
      normalized_fingerprints = parse_fingerprints
      return [] if normalized_fingerprints.empty?

      [
        {
          relation: [ DELEGATE_PERMISSION ],
          target: {
            namespace: "android_app",
            package_name: resolved_package_name,
            sha256_cert_fingerprints: normalized_fingerprints
          }
        }
      ]
    end

    private

    # Resolves the Android package name, falling back to DEFAULT_PACKAGE_NAME when blank.
    #
    # @return [String]
    def resolved_package_name
      @package_name.presence || DEFAULT_PACKAGE_NAME
    end

    # Normalizes, deduplicates, and strictly validates configured SHA-256 certificate fingerprints.
    #
    # @return [Array<String>]
    def parse_fingerprints
      entries = case @raw_fingerprints
      when Array
        @raw_fingerprints
      else
        @raw_fingerprints.to_s.split(/[\s,]+/)
      end

      entries
        .map { |fp| fp.to_s.strip.upcase }
        .select { |fp| SHA256_FINGERPRINT_PATTERN.match?(fp) }
        .uniq
    end
  end
end
