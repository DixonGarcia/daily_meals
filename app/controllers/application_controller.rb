# Base controller class from which all other web controllers inherit.
# Enforces single-owner session authentication across the web interface.
class ApplicationController < ActionController::Base
  # Rolling owner session lifetime (1 year).
  OWNER_SESSION_TTL = 365.days

  # Minimum elapsed time before sliding the encrypted owner_session cookie forward again.
  OWNER_SESSION_RENEWAL_INTERVAL = 24.hours

  # Cookie name persisting Android TWA / standalone App Mode across navigations.
  APP_MODE_COOKIE_NAME = :dm_app_mode

  # App Mode cookie lifetime (1 year).
  APP_MODE_COOKIE_TTL = 365.days

  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  before_action :detect_app_mode!
  before_action :require_authentication!
  before_action :refresh_owner_session_cookie!
  helper_method :authenticated?, :app_mode?

  # Allows unauthenticated (read-only) guest access to the specified controller actions.
  #
  # @param only [Array<Symbol>, Symbol] action names accessible without signing in
  # @return [void]
  def self.allow_guest_access(only:)
    skip_before_action :require_authentication!, only: only
  end

  private

  # Returns true when the current request is rendered in Android TWA / standalone App Mode.
  #
  # @return [Boolean]
  def app_mode?
    @app_mode == true
  end

  # Detects and persists Android TWA App Mode via ?source=app, android-app:// referrer,
  # or the dm_app_mode cookie, with ?source=web acting as an explicit opt-out back to browser mode.
  # Never writes database records.
  #
  # @return [void]
  def detect_app_mode!
    source = params[:source].to_s

    if source == "web"
      cookies.delete(APP_MODE_COOKIE_NAME) if cookies[APP_MODE_COOKIE_NAME].present?
      @app_mode = false
    elsif source == "app" || request.referer.to_s.start_with?("android-app://")
      @app_mode = true
      unless cookies[APP_MODE_COOKIE_NAME].to_s == "1"
        cookies[APP_MODE_COOKIE_NAME] = {
          value: "1",
          expires: APP_MODE_COOKIE_TTL.from_now,
          httponly: true,
          same_site: :lax,
          secure: request.ssl?
        }
      end
    else
      @app_mode = cookies[APP_MODE_COOKIE_NAME].to_s == "1"
    end
  end

  # Ensures the current browser holds a valid encrypted owner session cookie.
  # Redirects unauthenticated visitors to the login screen.
  #
  # @return [void]
  def require_authentication!
    return if authenticated?

    redirect_to new_session_path, alert: t("sessions.controller.unauthenticated")
  end

  # Verifies in constant time whether the encrypted owner_session cookie matches
  # the SHA-256 fingerprint of ENV["APP_ACCESS_PASSWORD"].
  # Supports both the rolling Hash payload (`{ "d" => digest, "r" => unix_ts }`)
  # and legacy plain-digest string cookies for seamless upgrades.
  # Fails closed (returns false) if ENV["APP_ACCESS_PASSWORD"] is blank.
  #
  # @return [Boolean] true if the current request is authenticated as the owner.
  def authenticated?
    expected_password = current_access_password
    return false if expected_password.blank?

    expected_digest = Digest::SHA256.hexdigest(expected_password)
    actual_digest, = parsed_owner_session_cookie
    return false if actual_digest.blank?

    ActiveSupport::SecurityUtils.secure_compare(actual_digest, expected_digest)
  end

  # Slides the encrypted owner_session cookie forward to OWNER_SESSION_TTL whenever
  # an authenticated owner visits after OWNER_SESSION_RENEWAL_INTERVAL has elapsed
  # (or upgrades a legacy plain-digest cookie on the first authenticated request).
  # Never writes cookies for unauthenticated guests.
  #
  # @return [void]
  def refresh_owner_session_cookie!
    return unless authenticated?

    _digest, renewed_at = parsed_owner_session_cookie
    return if renewed_at.positive? && (Time.current.to_i - renewed_at) < OWNER_SESSION_RENEWAL_INTERVAL.to_i

    write_owner_session_cookie!(Digest::SHA256.hexdigest(current_access_password))
  end

  # Issues or renews the encrypted rolling owner_session cookie.
  #
  # @param expected_digest [String] SHA-256 hex digest of the current access password.
  # @return [void]
  def write_owner_session_cookie!(expected_digest)
    cookies.encrypted[:owner_session] = {
      value: { "d" => expected_digest, "r" => Time.current.to_i },
      expires: OWNER_SESSION_TTL.from_now,
      httponly: true,
      same_site: :lax,
      secure: request.ssl?
    }
  end

  # Extracts the digest string and last-renewal Unix timestamp from the encrypted owner_session cookie.
  #
  # @return [Array(String, Integer)] `[digest, renewed_at_unix]`
  def parsed_owner_session_cookie
    raw = cookies.encrypted[:owner_session]
    case raw
    when Hash
      [ (raw["d"] || raw[:d]).to_s, (raw["r"] || raw[:r]).to_i ]
    when String
      [ raw, 0 ]
    else
      [ "", 0 ]
    end
  end

  # Reads the master access password from the environment (loaded from .env at boot in development).
  #
  # @return [String]
  def current_access_password
    ENV["APP_ACCESS_PASSWORD"].to_s
  end

  # Resolves the active household servings count from cookie or persisted HouseholdSetting default.
  #
  # @param household_setting [HouseholdSetting] Optional preloaded setting instance.
  # @return [Integer]
  def current_household_servings(household_setting = HouseholdSetting.current_or_default)
    stored = cookies[:shopping_servings].to_i
    return stored if stored.between?(1, ShoppingListGenerator::MAX_SERVINGS)

    household_setting.servings_multiplier
  end
end
