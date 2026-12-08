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
    response.headers["Cache-Control"] = "private, no-cache"

    if etag_matches?(request.headers["If-None-Match"], etag)
      response.headers["ETag"] = etag
      head :not_modified
      return
    end

    snapshot = ShoppingListCheckoff.snapshot_for_week(week.key)
    response.headers["ETag"] = snapshot[:etag]

    render json: {
      week_key: week.key,
      checkoffs: snapshot[:checkoffs],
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
  rescue ActionController::ParameterMissing
    render json: { error: t("shopping_lists.sync.invalid_payload") }, status: :unprocessable_content
  rescue ShoppingListCheckoffSyncService::ValidationError => e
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
  # Rejects oversized batches before allocating permitted parameter hashes.
  #
  # @return [Array<Hash>]
  # @raise [ShoppingListCheckoffSyncService::ValidationError] if changes exceed MAX_CHANGES_PER_SYNC.
  def extract_changes
    return [] if params[:changes].blank?

    if params[:changes].is_a?(Array) && params[:changes].size > ShoppingListCheckoffSyncService::MAX_CHANGES_PER_SYNC
      raise ShoppingListCheckoffSyncService::ValidationError,
            t("shopping_lists.sync.too_many_changes", max: ShoppingListCheckoffSyncService::MAX_CHANGES_PER_SYNC)
    end

    params.expect(changes: [ [ :ingredient_id, :checked, :client_updated_at ] ])
  end

  # Checks whether an HTTP If-None-Match header matches the current weak ETag per RFC 9110 §13.1.2.
  #
  # @param header_value [String, nil]
  # @param current_etag [String]
  # @return [Boolean]
  def etag_matches?(header_value, current_etag)
    return false if header_value.blank?

    normalized_current = normalize_weak_etag(current_etag)
    header_value.to_s.split(",").any? do |candidate|
      token = candidate.strip
      token == "*" || normalize_weak_etag(token) == normalized_current
    end
  end

  # Strips an optional weak ETag prefix ("W/") for weak comparison.
  #
  # @param etag [String]
  # @return [String]
  def normalize_weak_etag(etag)
    etag.to_s.strip.sub(%r{\AW/}, "")
  end
end
