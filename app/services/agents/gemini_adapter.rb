module Agents
  # Thin provider adapter wrapping GeminiClient (:menu profile, Full Flash default)
  # for tool-calling agent loops. Designed so alternative LLM providers can be evaluated
  # or swapped cleanly in FEAT-21B without changing Agents::Runner.
  class GeminiAdapter
    # Initializes the adapter with an optional GeminiClient instance.
    #
    # @param client [GeminiClient, nil]
    def initialize(client: nil)
      @client = client || GeminiClient.new(profile: :menu)
    end

    # Canonical provider identifier recorded on AgentRun.
    #
    # @return [String]
    def provider_name
      "gemini"
    end

    # Executes a single function-calling turn against Gemini.
    #
    # @param system_instruction [String]
    # @param contents [Array<Hash>]
    # @param tool_declarations [Array<Hash>]
    # @param read_timeout [Integer] Per-attempt HTTP read timeout in seconds.
    # @return [Hash]
    def chat_with_tools(system_instruction:, contents:, tool_declarations:, read_timeout: 45)
      @client.generate_with_tools(
        system_instruction: system_instruction,
        contents: contents,
        tool_declarations: tool_declarations,
        read_timeout: read_timeout
      )
    end
  end
end
