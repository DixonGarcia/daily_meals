# Base controller class from which all other web controllers inherit.
# Enforces single-owner session authentication across the web interface.
class ApplicationController < ActionController::Base
  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  before_action :require_authentication!
  before_action :refresh_owner_session_if_needed
  helper_method :authenticated?

  # Allows unauthenticated (read-only) guest access to the specified controller actions.
  #
  # @param only [Array<Symbol>, Symbol] action names accessible without signing in
  # @return [void]
  def self.allow_guest_access(only:)
    skip_before_action :require_authentication!, only: only
  end

  private

  # Ensures the current browser holds a valid encrypted owner session cookie.
  # Redirects unauthenticated HTML visitors to the login screen and returns 401 JSON
  # with a redirect_url for unauthenticated async JSON requests.
  #
  # @return [void]
  def require_authentication!
    return if authenticated?

    respond_to do |format|
      format.html do
        redirect_to new_session_path, alert: t("sessions.controller.unauthenticated")
      end
      format.json do
        render json: {
          ok: false,
          error: t("sessions.controller.unauthenticated"),
          redirect_url: new_session_path
        }, status: :unauthorized
      end
      format.any do
        redirect_to new_session_path, alert: t("sessions.controller.unauthenticated")
      end
    end
  end

  # Verifies in constant time whether the encrypted owner_session cookie matches
  # the SHA-256 fingerprint of ENV["APP_ACCESS_PASSWORD"] and has not expired.
  # Fails closed (returns false) if ENV["APP_ACCESS_PASSWORD"] is blank.
  #
  # @return [Boolean] true if the current request is authenticated as the owner.
  def authenticated?
    current_owner_session.present?
  end

  # Memoized, validated OwnerSession parsed from the encrypted owner_session cookie.
  #
  # @return [OwnerSession, nil]
  def current_owner_session
    return @current_owner_session if defined?(@current_owner_session)

    @current_owner_session = OwnerSession.from_cookie_payload(
      cookies.encrypted[OwnerSession::COOKIE_NAME],
      expected_password: current_access_password
    )
  end

  # Reissues the rolling owner_session cookie when the current request is authenticated
  # and the cookie is within the renewal window (or uses the legacy plain-digest format).
  # Never writes cookies for unauthenticated guests or recent sessions.
  #
  # @return [void]
  def refresh_owner_session_if_needed
    session = current_owner_session
    return unless session&.needs_renewal?

    write_owner_session_cookie!
  end

  # Issues and writes the encrypted rolling owner_session cookie with hardened attributes.
  #
  # @param now [Time] reference timestamp for cookie issuance and expiration
  # @return [OwnerSession]
  def write_owner_session_cookie!(now: Time.current)
    session = OwnerSession.issue(expected_password: current_access_password, now: now)
    cookies.encrypted[OwnerSession::COOKIE_NAME] = {
      value: session.to_cookie_payload,
      expires: session.expires_at,
      httponly: true,
      same_site: :lax,
      secure: request.ssl? || Rails.application.config.force_ssl
    }
    @current_owner_session = session
  end

  # Deletes the encrypted owner_session cookie and clears memoized session state.
  #
  # @return [void]
  def clear_owner_session_cookie!
    cookies.delete(OwnerSession::COOKIE_NAME)
    @current_owner_session = nil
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
