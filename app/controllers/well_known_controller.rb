# Public well-known metadata endpoints consumed by external verifiers (e.g., Android TWA Digital Asset Links).
# Inherits from ActionController::API to avoid cookies, CSRF tokens, or owner session redirects.
class WellKnownController < ActionController::API
  # GET /.well-known/assetlinks.json
  # Serves Google Digital Asset Links JSON for Android Trusted Web Activity verification.
  #
  # @return [void]
  def assetlinks
    expires_in 5.minutes, public: true
    render json: AndroidTwa::AssetLinksBuilder.new.build, content_type: "application/json"
  end
end
