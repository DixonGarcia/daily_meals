# Represents a single living (or historical) meal-plan change proposal inside an AiChatSession.
# Enforces at most one "active" proposal per session via a partial unique index, while retaining
# applied, superseded, and discarded proposals as collapsed one-line history entries.
class AiChatProposal < ApplicationRecord
  STATUSES = %w[active applied superseded discarded].freeze

  belongs_to :ai_chat_session
  belongs_to :ai_chat_message, optional: true

  validates :status, presence: true, inclusion: { in: STATUSES }

  scope :active, -> { where(status: "active") }
  scope :historical, -> { where.not(status: "active") }
  scope :ordered, -> { order(:created_at, :id) }

  # Checks whether this proposal is currently active and editable in place.
  #
  # @return [Boolean]
  def active?
    status == "active"
  end

  # Checks whether this proposal has been applied to the calendar/catalog.
  #
  # @return [Boolean]
  def applied?
    status == "applied"
  end

  # Checks whether this proposal was replaced by a newer proposal.
  #
  # @return [Boolean]
  def superseded?
    status == "superseded"
  end

  # Checks whether this proposal was discarded by the owner.
  #
  # @return [Boolean]
  def discarded?
    status == "discarded"
  end

  # Checks whether this proposal is no longer active and should render as a one-line history pill.
  #
  # @return [Boolean]
  def historical?
    !active?
  end

  # Checks whether this proposal contains any date-anchored slot changes.
  #
  # @return [Boolean]
  def changes?
    Array(proposed_changes).any?
  end

  # Counts how many slot changes are currently selected (defaulting missing "selected" flags to true).
  #
  # @return [Integer]
  def selected_changes_count
    Array(proposed_changes).count { |change| change.is_a?(Hash) && change["selected"] != false }
  end

  # Checks whether this proposal contains any newly proposed dishes.
  #
  # @return [Boolean]
  def new_dishes?
    Array(proposed_dishes).any?
  end

  # Computes the next sequential stable ID ("new_N") for a newly proposed dish in this proposal.
  #
  # @return [String]
  def next_new_dish_id
    max_num = Array(proposed_dishes).filter_map do |dish|
      id = (dish["id"] || dish[:id]).to_s
      match = id.match(/\Anew_(\d+)\z/)
      match[1].to_i if match
    end.max || 0

    "new_#{max_num + 1}"
  end

  # Returns the concise one-line Spanish summary for historical display in the chat thread.
  #
  # @return [String]
  def history_summary_line
    return applied_summary if applied_summary.present?

    case status
    when "applied"
      I18n.t("ai_chat_sessions.proposals.applied_fallback_summary")
    when "superseded"
      I18n.t("ai_chat_sessions.proposals.superseded_summary")
    when "discarded"
      I18n.t("ai_chat_sessions.proposals.discarded_summary")
    else
      I18n.t("ai_chat_sessions.proposals.card_title")
    end
  end
end
