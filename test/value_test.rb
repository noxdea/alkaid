# frozen_string_literal: true

require_relative "test_helper"

class ValueTest < Minitest::Test
  def test_values_are_immutable_and_support_data_construction
    progress = Alkaid::Progress.new(1, 2, 3)
    assert_equal Alkaid::Progress.new(files_scanned: 1, bytes_scanned: 2, matches: 3), progress
    assert_equal 4, progress.with(matches: 4).matches
    assert_same progress, progress.with
    assert_predicate progress, :frozen?
    refute_respond_to progress, :matches=
    assert_raises(ArgumentError) { Alkaid::Progress.new(files_scanned: 1, bytes_scanned: 2) }
    assert_raises(ArgumentError) { progress.with(unknown: 1) }
  end

  def test_matches_can_be_built_without_context
    match = Alkaid::Match.new("a", 1, 0, "x", [0...1])
    keywords = {path: "a", line_number: 1, byte_offset: 0, line: "x", ranges: [0...1]}
    assert_equal match, Alkaid::Match.new(**keywords)
    assert_equal [[], []], [match.before, match.after]
    assert_equal ["y"], match.with(after: ["y"]).after
    assert_equal ["y"], Alkaid::Match.new("a", 1, 0, "x", [0...1], ["y"]).before
    assert_raises(ArgumentError) { Alkaid::Match.new("a", 1, 0, "x") }
    assert_raises(ArgumentError) { Alkaid::Match.new(path: "a") }
  end
end
