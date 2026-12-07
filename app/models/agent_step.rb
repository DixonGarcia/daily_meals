# Represents a single tool call executed during an AgentRun.
# Captures structured tool arguments, summarized results, latency, and whether
# the step triggered or resolved a deterministic self-correction cycle.
#
# @attr [Integer] agent_run_id Foreign key to the parent AgentRun.
# @attr [Integer] step_number Sequential 1-based step index within the run.
# @attr [String] tool_name Name of the domain tool invoked by the LLM.
# @attr [Hash] arguments_json Arguments passed by the LLM to the tool.
# @attr [String] result_summary Short human-readable summary shown in the Inspector timeline.
# @attr [Hash] result_payload Structured JSON payload returned to the LLM.
# @attr [Integer] duration_ms Tool execution latency in milliseconds.
# @attr [Boolean] self_correction Whether this step reflects validation failure or self-correction.
# @attr [String] status Step outcome ("ok", "warning", or "error").
class AgentStep < ApplicationRecord
  # Allowed step execution statuses.
  STATUSES = %w[ok warning error].freeze

  belongs_to :agent_run

  validates :step_number, presence: true,
                          numericality: { only_integer: true, greater_than: 0 },
                          uniqueness: { scope: :agent_run_id }
  validates :tool_name, presence: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :duration_ms, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  # Checks whether this step completed cleanly without warnings or errors.
  #
  # @return [Boolean]
  def ok?
    status == "ok"
  end

  # Checks whether this step produced a recoverable warning or validation feedback.
  #
  # @return [Boolean]
  def warning?
    status == "warning"
  end

  # Checks whether this step encountered an execution error.
  #
  # @return [Boolean]
  def error?
    status == "error"
  end
end
