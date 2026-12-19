require "digest"

# Immutable value object encapsulating single-owner rolling session cookie
# generation, constant-time password digest validation, server-side expiration,
# and rolling renewal policy.
class OwnerSession
  COOKIE_NAME = :owner_session

  # Maximum cookie lifetime (kept below Chromium/TWA's 400-day upper limit).
  TTL = 365.days

  # Remaining lifetime threshold below which an authenticated request reissues the cookie.
  RENEWAL_THRESHOLD = 30.days

  # @return [String] SHA-256 hex digest of the master access password
  attr_reader :digest

  # @return [Time, nil] UTC timestamp when the session cookie was issued (nil for legacy cookies)
  attr_reader :issued_at

  # Computes the SHA-256 hexadecimal digest for a given password string.
  #
  # @param password [String]
  # @return [String]
  def self.digest_for(password)
    Digest::SHA256.hexdigest(password.to_s)
  end

  # Verifies a submitted password against the expected master password in constant time.
  # Fails closed (returns false) whenever expected_password is blank.
  #
  # @param submitted_password [String]
  # @param expected_password [String]
  # @return [Boolean]
  def self.valid_password?(submitted_password, expected_password:)
    expected = expected_password.to_s
    return false if expected.blank?

    ActiveSupport::SecurityUtils.secure_compare(
      digest_for(submitted_password.to_s),
      digest_for(expected)
    )
  end

  # Issues a fresh rolling OwnerSession stamped at +now+.
  #
  # @param expected_password [String]
  # @param now [Time]
  # @return [OwnerSession]
  # @raise [ArgumentError] if expected_password is blank
  def self.issue(expected_password:, now: Time.current)
    expected = expected_password.to_s
    raise ArgumentError, "expected_password must be present" if expected.blank?

    new(digest: digest_for(expected), issued_at: now, legacy: false)
  end

  # Parses and validates a decrypted cookie payload against +expected_password+ and +now+.
  # Supports both the structured rolling Hash payload and legacy plain-digest String cookies
  # (marking legacy cookies for immediate transparent upgrade).
  #
  # @param payload [Hash, String, nil] decrypted value from cookies.encrypted[:owner_session]
  # @param expected_password [String]
  # @param now [Time]
  # @return [OwnerSession, nil] a valid session or nil when invalid/expired
  def self.from_cookie_payload(payload, expected_password:, now: Time.current)
    expected = expected_password.to_s
    return nil if expected.blank?

    expected_digest = digest_for(expected)

    case payload
    when Hash
      build_from_structured_payload(payload, expected_digest: expected_digest, now: now)
    when String
      build_from_legacy_payload(payload, expected_digest: expected_digest)
    end
  end

  # @param payload [Hash]
  # @param expected_digest [String]
  # @param now [Time]
  # @return [OwnerSession, nil]
  def self.build_from_structured_payload(payload, expected_digest:, now:)
    actual_digest = payload["digest"]
    issued_epoch = payload["issued_at"]
    return nil unless actual_digest.is_a?(String) && actual_digest.present?
    return nil unless issued_epoch.is_a?(Integer) && issued_epoch.positive?
    return nil unless ActiveSupport::SecurityUtils.secure_compare(actual_digest, expected_digest)

    session = new(digest: expected_digest, issued_at: Time.at(issued_epoch).utc, legacy: false)
    return nil if session.expired?(now: now)

    session
  end
  private_class_method :build_from_structured_payload

  # @param payload [String]
  # @param expected_digest [String]
  # @return [OwnerSession, nil]
  def self.build_from_legacy_payload(payload, expected_digest:)
    return nil if payload.blank?
    return nil unless ActiveSupport::SecurityUtils.secure_compare(payload, expected_digest)

    new(digest: expected_digest, issued_at: nil, legacy: true)
  end
  private_class_method :build_from_legacy_payload

  # @param digest [String] SHA-256 hex digest of the master password
  # @param issued_at [Time, nil] timestamp when issued
  # @param legacy [Boolean] whether this session came from a legacy plain-digest cookie
  def initialize(digest:, issued_at:, legacy: false)
    @digest = digest
    @issued_at = issued_at&.utc
    @legacy = legacy ? true : false
  end

  # @return [Boolean] true if parsed from a pre-rolling plain-digest cookie
  def legacy?
    @legacy
  end

  # @return [Time, nil] expiration timestamp of this session
  def expires_at
    return nil if issued_at.nil?

    issued_at + TTL
  end

  # @param now [Time]
  # @return [Boolean] true if this session has reached or passed its TTL
  def expired?(now: Time.current)
    return false if legacy?

    now >= expires_at
  end

  # Returns true when the cookie should be reissued (legacy format or fewer than
  # RENEWAL_THRESHOLD remaining before expiration).
  #
  # @param now [Time]
  # @return [Boolean]
  def needs_renewal?(now: Time.current)
    return true if legacy?

    (expires_at - now) < RENEWAL_THRESHOLD
  end

  # Serializes the session into the Hash stored inside the encrypted cookie.
  #
  # @return [Hash{String => String, Integer}]
  def to_cookie_payload
    {
      "digest" => digest,
      "issued_at" => issued_at.to_i
    }
  end
end
