# Represents a persisted conversational session with the Gemini AI Copilot,
# strictly isolated into either "menu" (weekly meal planning) or "pantry" (inventory updates) mode.
class AiChatSession < ApplicationRecord
  STATUSES = %w[active applied].freeze
  MODES = %w[menu pantry].freeze

  has_many :ai_chat_messages, -> { order(:created_at, :id) }, dependent: :destroy
  has_many :ai_chat_proposals, -> { order(:created_at, :id) }, dependent: :destroy
  has_one :active_proposal, -> { where(status: "active") }, class_name: "AiChatProposal", inverse_of: :ai_chat_session

  validates :title, presence: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :mode, presence: true, inclusion: { in: MODES }

  scope :menu_mode, -> { where(mode: "menu") }
  scope :pantry_mode, -> { where(mode: "pantry") }

  # Checks whether the session is currently active (not yet applied to the calendar).
  #
  # @return [Boolean]
  def active?
    status == "active"
  end

  # Checks whether the session's proposed plan has been loaded into the weekly calendar.
  #
  # @return [Boolean]
  def applied?
    status == "applied"
  end

  # Checks whether this session belongs to the weekly menu planning workspace.
  #
  # @return [Boolean]
  def menu_mode?
    mode == "menu"
  end

  # Checks whether this session belongs to the pantry & fridge inventory workspace.
  #
  # @return [Boolean]
  def pantry_mode?
    mode == "pantry"
  end

  # Checks whether this pantry session has unconfirmed inventory change proposals.
  #
  # @return [Boolean]
  def pending_pantry_changes?
    Array(pending_pantry_changes).any?
  end

  # Checks whether this menu session has active date-anchored slot change proposals.
  #
  # @return [Boolean]
  def proposed_changes?
    Array(proposed_changes).any?
  end

  # Checks whether this menu session has a staged plan (date-anchored proposed_changes or legacy proposed_plan).
  #
  # @return [Boolean]
  def staged_plan?
    proposed_changes? || Array(proposed_plan).any?
  end

  # Checks whether this menu session has any persisted conversation rules (day exceptions or week constraints).
  #
  # @return [Boolean]
  def conversation_rules?
    Array(conversation_rules).any?
  end

  # Returns the normalized array of active conversation rule hashes persisted on this session.
  #
  # @return [Array<Hash>]
  def active_conversation_rules
    Array(conversation_rules).select { |r| r.is_a?(Hash) }.map(&:stringify_keys)
  end

  # Returns the PlanningWeek targeted by this chat session.
  # Falls back to PlanningWeek.default_for_planning when week_start_date is not set.
  #
  # @return [PlanningWeek]
  def target_week
    week_start_date ? PlanningWeek.new(week_start_date) : PlanningWeek.default_for_planning
  end
end
