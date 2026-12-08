# frozen_string_literal: true

# flow_options_test.rb - the model and the effort level that maf add saves for an agent.
require "minitest/autorun"
require_relative "board_guard"
require_relative "../lib/maf/cli"

class FlowOptionsTest < Minitest::Test
  LEVELS = { "gpt-a" => %w[low xhigh], "gpt-b" => %w[low high] }.freeze

  def setup
    @efforts = Maf::Flow::Models.method(:efforts)
    Maf::Flow::Models.define_singleton_method(:efforts) { |_harness, model| LEVELS[model] }
  end

  def teardown = Maf::Flow::Models.define_singleton_method(:efforts, @efforts)

  def options(*argv) = Maf::Flow::Options.new(argv).parse
  def saved(model, effort) = { harness: "codex", role: "tester", saved_model: model, saved_effort: effort }

  def test_a_new_model_keeps_a_level_that_it_lists
    assert_equal "low", options("--model", "tester=gpt-b").effort_for(saved("gpt-a", "low"))
  end

  def test_a_new_model_drops_a_level_that_it_does_not_list
    assert_nil options("--model", "tester=gpt-b").effort_for(saved("gpt-a", "xhigh"))
  end

  def test_the_same_model_keeps_its_level
    assert_equal "xhigh", options("--model", "tester=gpt-a").effort_for(saved("gpt-a", "xhigh"))
  end

  # An older maf told users to write anthropic/claude-...; Claude Code rejects that name.
  def test_a_claude_model_loses_the_provider_prefix
    agent = { harness: "claude", role: "tester", saved_model: "anthropic/claude-opus-5-5" }
    assert_equal "claude-opus-5-5", options.model_for(agent)
  end

  def test_the_provider_prefix_alone_is_not_a_new_model
    agent = { harness: "claude", role: "tester", saved_model: "anthropic/claude-opus-5-5", saved_effort: "medium" }
    Maf::Flow::Models.define_singleton_method(:efforts) { |_harness, _model| [] }
    assert_equal "medium", options("--model", "tester=claude-opus-5-5").effort_for(agent)
  end
end
