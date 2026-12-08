# Represents a single execution of the autonomous weekly meal planner agent.
# Persists execution metadata, LLM token usage, observability metrics, the proposed
# weekly draft plan, Spanish rationale, and Human-in-the-Loop approval status.
#
# @attr [String] trigger Origin of the run ("manual" or "scheduled").
# @attr [String] status Lifecycle state ("running", "awaiting_approval", "approved", "discarded", "failed", or "skipped").
# @attr [String, nil] skip_reason Machine-readable reason when status is "skipped" (0 LLM tokens consumed).
# @attr [String] target_week_key Canonical ISO week key (e.g. "2026-W50").
# @attr [Date] week_start_date Monday date of the target ISO week.
# @attr [String] goal_prompt Optional owner instructions for this run.
# @attr [Hash] parameters Normalized planning parameters (days_scope, prioritize_pantry, etc.).
# @attr [String] provider LLM provider identifier (e.g. "gemini").
# @attr [String, nil] llm_model Actual LLM model name that served the run.
# @attr [Integer, nil] duration_ms Total wall-clock duration in milliseconds.
# @attr [Integer] input_tokens Accumulated prompt tokens across tool-calling turns.
# @attr [Integer] output_tokens Accumulated candidate tokens across tool-calling turns.
# @attr [Integer] steps_count Number of tool-calling steps recorded for this run.
# @attr [Array<Hash>] draft_plan Proposed weekly schedule entries awaiting owner approval.
# @attr [String] rationale Concise Spanish summary explaining the agent's choices.
# @attr [Hash] validation_summary Deterministic PlanValidator output for the saved draft.
# @attr [Hash] shopping_preview Net shopping list preview computed against pantry inventory.
# @attr [String, nil] error_message Human-readable error message when status is "failed".
# @attr [ActiveSupport::TimeWithZone, nil] approved_at Timestamp when the owner approved and applied the draft.
# @attr [ActiveSupport::TimeWithZone, nil] discarded_at Timestamp when the owner discarded the draft.
class AgentRun < ApplicationRecord
  # Allowed run trigger sources.
  TRIGGERS = %w[manual scheduled].freeze

  # Allowed lifecycle statuses.
  STATUSES = %w[running awaiting_approval approved discarded failed skipped].freeze

  # Allowed skip reasons recorded when a scheduled run is bypassed with 0 LLM tokens.
  SKIP_REASONS = %w[
    auto_plan_disabled
    missing_api_key
    empty_catalog
    week_already_planned
    existing_draft_or_approved
    already_running
  ].freeze

  # Duration after which a stuck `running` record is considered stale and recovered.
  STALE_RUNNING_TIMEOUT = 15.minutes

  # Default planning parameters aligned with FEAT-21A (Mon-Sun + pantry priority).
  DEFAULT_PARAMETERS = {
    "days_scope" => "full_week",
    "include_lunch" => true,
    "include_dinner" => true,
    "prioritize_pantry" => true,
    "avoid_repetition" => true
  }.freeze

  has_many :agent_steps, -> { order(:step_number) }, dependent: :destroy

  before_validation :sync_week_start_date

  validates :trigger, presence: true, inclusion: { in: TRIGGERS }
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :provider, presence: true
  validates :target_week_key, presence: true
  validates :week_start_date, presence: true
  validates :goal_prompt, length: { maximum: 500 }
  validates :skip_reason, inclusion: { in: SKIP_REASONS }, allow_nil: true
  validate :validate_target_week_key_format

  scope :recent, -> { order(created_at: :desc, id: :desc) }
  scope :awaiting_approval, -> { where(status: "awaiting_approval") }
  scope :active_running, -> { where(status: "running").where("updated_at >= ?", STALE_RUNNING_TIMEOUT.ago) }
  scope :skipped, -> { where(status: "skipped") }
  scope :scheduled, -> { where(trigger: "scheduled") }
  scope :manual, -> { where(trigger: "manual") }
  scope :for_week, ->(week_key) { where(target_week_key: week_key.to_s) }

  # Marks stuck `running` executions older than `timeout` as `failed` so they cannot
  # permanently block future scheduled runs via the partial unique running index.
  #
  # @param timeout [ActiveSupport::Duration] Age threshold after which a running record is stale.
  # @return [Integer] Number of stale runs recovered.
  def self.recover_stale_running!(timeout: STALE_RUNNING_TIMEOUT)
    cutoff = Time.current - timeout
    where(status: "running")
      .where("updated_at < ?", cutoff)
      .update_all(
        status: "failed",
        error_message: I18n.t("agent_runs.errors.stale_running_recovered"),
        updated_at: Time.current
      )
  end

  # Returns the PlanningWeek value object targeted by this run.
  #
  # @return [PlanningWeek]
  def target_week
    PlanningWeek.new(week_start_date)
  end

  # Returns normalized planning parameters merged with DEFAULT_PARAMETERS.
  #
  # @return [Hash{String => Object}]
  def effective_parameters
    DEFAULT_PARAMETERS.merge((parameters || {}).stringify_keys)
  end

  # Returns the total token usage (input + output) across all turns.
  #
  # @return [Integer]
  def total_tokens
    input_tokens.to_i + output_tokens.to_i
  end

  # Checks whether the agent is currently executing.
  #
  # @return [Boolean]
  def running?
    status == "running"
  end

  # Checks whether the run produced a draft waiting for owner approval.
  #
  # @return [Boolean]
  def awaiting_approval?
    status == "awaiting_approval"
  end

  # Checks whether the owner approved and applied this draft to meal_plans.
  #
  # @return [Boolean]
  def approved?
    status == "approved"
  end

  # Checks whether the owner discarded this draft.
  #
  # @return [Boolean]
  def discarded?
    status == "discarded"
  end

  # Checks whether the run failed before producing an approved draft.
  #
  # @return [Boolean]
  def failed?
    status == "failed"
  end

  # Checks whether the run was skipped by the quota/idempotency guard with 0 LLM tokens.
  #
  # @return [Boolean]
  def skipped?
    status == "skipped"
  end

  # Checks whether the run was triggered automatically by the recurring background job.
  #
  # @return [Boolean]
  def scheduled?
    trigger == "scheduled"
  end

  # Checks whether the draft can still be edited and approved by the owner.
  #
  # @return [Boolean]
  def editable?
    awaiting_approval?
  end

  # Checks whether any step in this run involved deterministic self-correction.
  #
  # @return [Boolean]
  def self_corrected?
    if association(:agent_steps).loaded?
      agent_steps.any?(&:self_correction?)
    else
      agent_steps.where(self_correction: true).exists?
    end
  end

  private

  # Populates week_start_date from a valid target_week_key when omitted.
  #
  # @return [void]
  def sync_week_start_date
    return if target_week_key.blank?

    parsed = PlanningWeek.parse_strict(target_week_key)
    self.week_start_date = parsed.start_date if parsed && week_start_date.blank?
  end

  # Ensures target_week_key is a strictly valid ISO week key and matches week_start_date.
  #
  # @return [void]
  def validate_target_week_key_format
    return if target_week_key.blank?

    parsed = PlanningWeek.parse_strict(target_week_key)
    unless parsed
      errors.add(:target_week_key, :invalid)
      return
    end

    if week_start_date.present? && week_start_date != parsed.start_date
      errors.add(:week_start_date, :invalid)
    end
  end
end
