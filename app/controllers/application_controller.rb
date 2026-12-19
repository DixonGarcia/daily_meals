# Base controller class from which all other web controllers inherit.
# Enforces single-owner session authentication across the web interface.
class ApplicationController < ActionController::Base
  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Cookie name and lifetime used to persist Android TWA / installed PWA App Mode.
  APP_MODE_COOKIE = :app_mode
  APP_MODE_COOKIE_TTL = 1.year

  before_action :detect_app_mode!
  before_action :require_authentication!
  helper_method :authenticated?, :app_mode?

  # Allows unauthenticated (read-only) guest access to the specified controller actions.
  #
  # @param only [Array<Symbol>, Symbol] action names accessible without signing in
  # @return [void]
  def self.allow_guest_access(only:)
    skip_before_action :require_authentication!, only: only
  end

  private

  # Detects and persists App Mode when DailyMeals is launched from the installed PWA
  # (`/?source=app`) or Android TWA (`android-app://` referrer), and clears it when
  # explicitly exited via `?source=web`. Normal browser visits remain untouched.
  #
  # @return [void]
  def detect_app_mode!
    if params[:source] == "web"
      cookies.delete(APP_MODE_COOKIE)
      @app_mode = false
    elsif params[:source] == "app" || android_app_referrer?
      cookies[APP_MODE_COOKIE] = {
        value: "1",
        expires: APP_MODE_COOKIE_TTL.from_now,
        httponly: true,
        same_site: :lax,
        secure: request.ssl?
      }
      @app_mode = true
    else
      @app_mode = (cookies[APP_MODE_COOKIE] == "1")
    end
  end

  # Returns whether the current request is rendering in installed App Mode.
  #
  # @return [Boolean]
  def app_mode?
    @app_mode == true
  end

  # Checks whether the request originated from an Android Trusted Web Activity.
  #
  # @return [Boolean]
  def android_app_referrer?
    request.referer.to_s.start_with?("android-app://")
  end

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
  # the SHA-256 fingerprint of ENV["APP_ACCESS_PASSWORD"].
  # Fails closed (returns false) if ENV["APP_ACCESS_PASSWORD"] is blank.
  #
  # @return [Boolean] true if the current request is authenticated as the owner.
  def authenticated?
    expected_password = current_access_password
    return false if expected_password.blank?

    expected_digest = Digest::SHA256.hexdigest(expected_password)
    actual_digest = cookies.encrypted[:owner_session].to_s
    return false if actual_digest.blank?

    ActiveSupport::SecurityUtils.secure_compare(actual_digest, expected_digest)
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
