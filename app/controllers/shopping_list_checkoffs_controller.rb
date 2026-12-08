# Owner-only JSON endpoints for real-time household synchronization of shopping list check-offs.
# Supports conditional ETag polling (304 Not Modified) and offline-resilient LWW batch syncing.
class ShoppingListCheckoffsController < ApplicationController
  rate_limit to: 60, within: 1.minute, only: :sync, with: -> {
    render json: { error: t("shopping_lists.sync.rate_limited") }, status: :too_many_requests
  }

  # GET /shopping_list/checkoffs?week=YYYY-WNN
  # Returns the persisted check-off map for the requested ISO week, with ETag 304 support.
  #
  # @return [void]
  def index
    week = PlanningWeek.parse_strict(params[:week])
    unless week
      render json: { error: t("shopping_lists.sync.invalid_week") }, status: :unprocessable_content
      return
    end

    etag = ShoppingListCheckoff.etag_for_week(week.key)
    response.headers["ETag"] = etag
    response.headers["Cache-Control"] = "private, no-cache"

    if request.headers["If-None-Match"].to_s.strip == etag
      head :not_modified
      return
    end

    render json: {
      week_key: week.key,
      checkoffs: ShoppingListCheckoff.serialized_for_week(week.key),
      server_time: Time.current.utc.iso8601(3)
    }, status: :ok
  end

  # POST /shopping_list/checkoffs/sync
  # Applies a batch of offline/online check-off toggles via Last-Write-Wins (LWW) semantics.
  #
  # @return [void]
  def sync
    week_key = params.expect(:week_key)
    changes = extract_changes

    result = ShoppingListCheckoffSyncService.new(
      week_key: week_key,
      changes: changes
    ).call!

    response.headers["ETag"] = result[:etag]
    response.headers["Cache-Control"] = "private, no-cache"

    render json: {
      week_key: result[:week_key],
      applied_count: result[:applied_count],
      stale_count: result[:stale_count],
      checkoffs: result[:checkoffs],
      server_time: result[:server_time]
    }, status: :ok
  rescue ActionController::ParameterMissing, ShoppingListCheckoffSyncService::ValidationError => e
    render json: { error: e.message }, status: :unprocessable_content
  end

  private

  # Overrides ApplicationController#require_authentication! so JSON sync/poll requests
  # receive a structured 401 Unauthorized response instead of an HTML redirect.
  #
  # @return [void]
  def require_authentication!
    return if authenticated?

    respond_to do |format|
      format.json do
        render json: {
          error: t("sessions.controller.unauthenticated"),
          login_url: new_session_path
        }, status: :unauthorized
      end
      format.html do
        redirect_to new_session_path, alert: t("sessions.controller.unauthenticated")
      end
    end
  end

  # Extracts permitted check-off change payloads safely using Rails 8 params.expect when present.
  #
  # @return [Array<Hash>]
  def extract_changes
    return [] if params[:changes].blank?

    params.expect(changes: [ [ :ingredient_id, :checked, :client_updated_at ] ])
  end
end
