# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

class SearchTest < Minitest::Test
  Worker = Alkaid.const_get(:SearchWorker, false)

  def test_serial_and_spawned_workers_match_unicode_byte_oracle
    with_tree do |root|
      corpus = {
        "b.rb" => "日本 apple apple\r\n😀 apple\n",
        "a.txt" => "Apple\n",
        "a/z.rb" => "apple\n",
        "a.rb" => "apple\n"
      }
      corpus.each { |path, text| write(root, path, text) }
      expected = [
        ["a.rb", 1, 0, "apple\n", [0...5]],
        ["a.txt", 1, 0, "Apple\n", [0...5]],
        ["a/z.rb", 1, 0, "apple\n", [0...5]],
        ["b.rb", 1, 7, "日本 apple apple\r\n", [7...12]],
        ["b.rb", 1, 13, "日本 apple apple\r\n", [13...18]],
        ["b.rb", 2, 25, "😀 apple\n", [5...10]]
      ]

      serial = Alkaid::Search.new(root, pattern: "apple", ignore_case: true, workers: 1, hidden: true).run
      record_children do |pids|
        parallel = Alkaid::Search.new(root, pattern: /apple/i, workers: 3, hidden: true).run
        assert_equal 3, pids.length
        assert_equal expected, parallel.map { |match| [match.path, match.line_number, match.byte_offset, match.line, match.ranges] }
        assert_equal serial, parallel
      end
    end
  end

  def test_literal_regexp_word_glob_extension_and_ignore_options
    with_tree do |root|
      write(root, "lib/a.rb", "cat cats CAT\n")
      write(root, "lib/a.txt", "cat\n")
      write(root, "vendor/a.rb", "cat\n")
      write(root, ".hidden.rb", "cat\n")
      ignore = Object.new
      ignore.define_singleton_method(:ignored?) do |candidate, directory: false|
        candidate == "vendor" || candidate.start_with?("vendor/")
      end

      options = {pattern: "cat", ignore_case: true, whole_word: true, include: ["**/*.rb"],
                 exclude: ["**/generated/**"], ignore: ignore, workers: 1}
      matches = Alkaid::Search.new(root, **options).run
      assert_equal ["lib/a.rb", "lib/a.rb"], matches.map(&:path)
      assert_equal [0...3, 9...12], matches.map { |match| match.ranges.first }

      regexp = Alkaid::Search.new(root, pattern: "c.t", regexp: true, extensions: ["txt"], workers: 1).run
      assert_equal ["lib/a.txt"], regexp.map(&:path)
    end
  end

  def test_binary_invalid_utf8_oversize_and_missing_files_are_skipped
    with_tree do |root|
      write(root, "binary", "needle\n\0")
      write(root, "invalid", "needle\n\xff".b)
      write(root, "large", "needle!!!")
      write(root, "valid", "needle\n")
      [1, 2].each do |workers|
        search = Alkaid::Search.new(root, pattern: "needle", max_file_size: 8, workers: workers,
          paths: %w[binary invalid large missing valid])
        assert_equal Alkaid::Progress.new(files_scanned: 0, bytes_scanned: 0, matches: 0), search.progress
        assert_equal ["valid"], search.run.map(&:path)
        assert_equal Alkaid::Progress.new(files_scanned: 3, bytes_scanned: 23, matches: 1), search.progress
      end

      File.open(File.join(root, "hard-limit"), "wb") { |file| file.truncate(Worker::MAX_FILE_BYTES + 1) }
      assert_empty Alkaid::Search.new(root, pattern: /./, max_file_size: nil, workers: 1,
        paths: ["hard-limit"]).run
      assert_equal ["valid"], Alkaid::Search.new(root, pattern: "needle", max_file_size: nil, workers: 2,
        paths: %w[hard-limit valid]).run.map(&:path)
    end
  end

  def test_limit_is_deterministic_and_results_stream_in_order
    with_tree do |root|
      %w[a b c d].each { |path| write(root, path, "日x" * 1_000) }
      yielded = []
      search = Alkaid::Search.new(root, pattern: /x/, workers: 4, max_matches: 257, hidden: true)
      result = search.run { |match| yielded << match }

      assert_equal result, yielded
      assert_equal 257, result.length
      assert_equal ["a"], result.map(&:path).uniq
      assert_equal((0...257).map { |index| index * 4 + 3 }, result.map(&:byte_offset))
      assert_equal 257, search.progress.matches
    end
  end

  def test_zero_width_and_line_ending_matches_keep_byte_ranges
    with_tree do |root|
      write(root, "a", "日😀\r\n")
      assert_equal [0, 3, 7], Alkaid::Search.new(root, pattern: /(?=.)/, workers: 1).run.map(&:byte_offset)
      newline = Alkaid::Search.new(root, pattern: /\r?\n/, workers: 1).run.first
      assert_equal "日😀\r\n", newline.line
      assert_equal [7...9], newline.ranges
      [/^/, /$/, /(?=.)/, /a|(?=b)/].each do |expression|
        write(root, "scan", "ab\n日\n")
        expected = "ab\n日\n".to_enum(:scan, expression).map { Regexp.last_match.byteoffset(0).first }
        actual = Alkaid::Search.new(root, pattern: expression, workers: 1, paths: ["scan"]).run.map(&:byte_offset)
        assert_equal expected, actual
      end
    end
  end

  def test_multiline_patterns_report_the_full_matching_excerpt
    with_tree do |root|
      write(root, "a", "zero\nfoo\nbar\nend\n")
      write(root, "z", "none\n")
      expected = [["a", 2, 5, "foo\nbar\n", [0...7]]]

      [1, 2].each do |workers|
        matches = Alkaid::Search.new(root, pattern: /foo\nbar/, workers: workers, paths: %w[a z]).run
        assert_equal expected,
          matches.map { |match| [match.path, match.line_number, match.byte_offset, match.line, match.ranges] }
      end
      assert_equal [17], Alkaid::Search.new(root, pattern: /\z/, workers: 1, paths: ["a"]).run.map(&:byte_offset)
      write(root, "short", "foo\nb\nc")
      {/foo\nb/ => "foo\nb\n", /foo\n/ => "foo\n", /b\nc/ => "b\nc"}.each do |pattern, line|
        assert_equal [line], Alkaid::Search.new(root, pattern: pattern, workers: 1, paths: ["short"]).run.map(&:line)
      end
      write(root, "short", "x")
      assert_equal [[1, "x"]], Alkaid::Search.new(root, pattern: /\z/, workers: 1, paths: ["short"]).run.map { |match| [match.byte_offset, match.line] }
    end
  end

  def test_parallel_multiline_results_stay_ordered_across_batches
    with_tree do |root|
      paths = Array.new(520) { |index| format("%04d", index) }
      paths.each { |path| write(root, path, "foo\nbar\n") }
      matches = Alkaid::Search.new(root, pattern: /foo\nbar/, workers: 4).run

      assert_equal paths, matches.map(&:path)
      assert matches.all? { |match| match.line_number == 1 && match.byte_offset == 0 && match.ranges == [0...7] }
      limited = Alkaid::Search.new(root, pattern: /foo\nbar/, workers: 4, max_matches: 257).run
      assert_equal paths.first(257), limited.map(&:path)
    end
  end

  def test_cancel_stops_children_discards_return_value_and_reaps_processes
    with_tree do |root|
      %w[a b c d].each { |path| write(root, path, "x" * 500_000) }
      before = Thread.list
      search = Alkaid::Search.new(root, pattern: /x/, workers: 4)
      streamed = []
      record_children do |pids|
        result = search.run do |match|
          streamed << match
          search.cancel
        end
        assert_empty result
        assert_equal 4, pids.length
      end
      refute_empty streamed
      assert_empty Thread.list - before
    end
  end

  def test_external_cancellation_discards_serial_results
    with_tree do |root|
      write(root, "large", "x" * 100_000)
      calls = 0
      search = Alkaid::Search.new(root, pattern: /x/, workers: 1, cancelled: -> { (calls += 1) >= 10 })
      assert_empty search.run
      assert_equal 10, calls
    end
  end

  def test_external_cancellation_interrupts_path_collection
    with_tree do |root|
      write(root, "one", "x")
      calls = 0
      paths = Array.new(1_000) { |index| "missing-#{index}" } << "../refused"
      search = Alkaid::Search.new(root, pattern: "x", workers: 1, paths: paths,
        cancelled: -> { (calls += 1) >= 5 })
      assert_empty search.run
      assert_equal 5, calls
      assert_equal 0, search.progress.files_scanned
    end
  end

  def test_external_cancellation_interrupts_directory_walking
    with_tree do |root|
      100.times { |index| FileUtils.mkdir(File.join(root, format("%03d", index))) }
      calls = 0
      stopped = false
      cancelled = -> { calls += 1 unless stopped; stopped = calls >= 5 }
      search = Alkaid::Search.new(root, pattern: "x", workers: 1, cancelled: cancelled)

      assert_empty search.run
      assert_equal 5, calls
    end
  end

  def test_cancelling_at_the_last_match_discards_the_results_and_the_search_can_run_again
    with_tree do |root|
      write(root, "one", "x")
      search = Alkaid::Search.new(root, pattern: "x", workers: 1)
      assert_empty search.run { search.cancel }
      assert_equal ["one"], search.run.map(&:path)
      assert_equal 1, search.progress.matches
    end
  end

  def test_a_running_search_cannot_be_started_again
    with_tree do |root|
      write(root, "one", "x")
      search = Alkaid::Search.new(root, pattern: "x", workers: 1)
      result = search.run do
        2.times { assert_raises(Alkaid::Error) { search.run } }
      end
      assert_equal 1, result.length
    end
  end

  def test_callback_failure_still_reaps_workers
    with_tree do |root|
      %w[a b].each { |path| write(root, path, "x\n") }
      record_children do
        error = assert_raises(RuntimeError) do
          Alkaid::Search.new(root, pattern: "x", workers: 2).run { raise "stop" }
        end
        assert_equal "stop", error.message
      end
    end
  end

  def test_parallel_progress_is_collected_while_the_first_partition_is_busy
    with_tree do |root|
      write(root, "000-slow", "b")
      1_199.times { |index| write(root, format("%04d-fast", index + 1), "b") }
      search = Alkaid::Search.new(root, pattern: "x", workers: 4)
      spawn, pids = Process.method(:spawn), []
      replacement = lambda do |*args, **options|
        # Hold the first worker until cancellation, independent of startup speed.
        args = [*args[0...-1], "-e", "sleep 60"] if pids.empty?
        spawn.call(*args, **options).tap { |pid| pids << pid }
      end
      Process.stub(:spawn, replacement) do
        thread = Thread.new { search.run }
        begin
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
          sleep(0.01) while thread.alive? && search.progress.files_scanned < 512 &&
            Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          assert_operator search.progress.files_scanned, :>=, 512
          assert thread.alive?, "the first worker should still be blocked"
        ensure
          search.cancel
          assert thread.join(2), "parallel search did not stop after cancellation"
        end
        assert_empty thread.value
      end
      pids.each { |pid| assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) } }
    end
  end

  def test_worker_crash_and_spawn_failure_do_not_leave_processes
    with_tree do |root|
      %w[a b].each { |path| write(root, path, "x") }
      spawn, pids = Process.method(:spawn), []
      replacement = lambda do |*args, **options|
        pid = spawn.call(*args[0...-1], "-e", "exit! 17", **options)
        pids << pid
        pid
      end
      Process.stub(:spawn, replacement) do
        assert_raises(IOError, EOFError, Errno::EPIPE) { Alkaid::Search.new(root, pattern: "x", workers: 2).run }
      end
      pids.each { |pid| assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) } }

      count, children = 0, []
      Process.stub(:spawn, lambda { |*args, **options|
        (count += 1) == 2 ? (raise Errno::EAGAIN) : spawn.call(*args, **options).tap { |pid| children << pid }
      }) do
        assert_raises(Errno::EAGAIN) { Alkaid::Search.new(root, pattern: "x", workers: 2).run }
      end
      children.each { |pid| assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) } }
    end
  end

  def test_worker_crash_does_not_stop_healthy_partitions
    with_tree do |root|
      paths = Array.new(300) { |index| format("%03d", index) }
      paths.each { |path| write(root, path, "x") }
      # The first worker gets the first and the last of three batches.
      [nil, 1].each do |limit|
        spawn, calls, streamed, pids = Process.method(:spawn), 0, [], []
        replacement = lambda do |*args, **options|
          calls += 1
          (calls == 1 ? spawn.call(*args[0...-1], "-e", "exit! 17", **options) : spawn.call(*args, **options)).tap do |pid|
            pids << pid
          end
        end
        Process.stub(:spawn, replacement) do
          assert_raises(IOError, EOFError, Errno::EPIPE) do
            Alkaid::Search.new(root, pattern: "x", workers: 2, max_matches: limit).run { |match| streamed << match.path }
          end
        end
        assert_equal paths[128...256].first(limit || 128), streamed
        pids.each { |pid| assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) } }
      end
    end
  end

  def test_an_error_in_one_worker_does_not_stop_the_others
    with_tree do |root|
      write(root, "a", "a" * 20_000 + "!")
      write(root, "b", "x")
      streamed = []
      search = Alkaid::Search.new(root, pattern: Regexp.new('^(a+)+\\1$|x', timeout: 0.05), workers: 2)
      assert_raises(IOError) { search.run { |match| streamed << match.path } }
      assert_equal ["b"], streamed
    end
  end

  def test_timeout_and_worker_frame_validation
    with_tree do |root|
      %w[a b].each { |path| write(root, path, "a" * 20_000 + "!") }
      expression = Regexp.new('^(a+)+\\1$', timeout: 0.001)
      assert_raises(Regexp::TimeoutError) { Alkaid::Search.new(root, pattern: expression, workers: 1).run }
      error = assert_raises(IOError) { Alkaid::Search.new(root, pattern: expression, workers: 2).run }
      assert_match(/Regexp::TimeoutError/, error.message)
    end

    assert_raises(ArgumentError) { Regexp.new("x", timeout: 0) }
    assert_raises(TypeError) { Regexp.new("x", timeout: "1") }
    seen = 0
    Worker.each_match("xx", Regexp.new("x", timeout: 0.001), nil) { seen += 1; sleep 0.01 }
    assert_equal 2, seen
    unbounded = Regexp.new("x", timeout: Float::INFINITY)
    with_tree do |root|
      %w[a b].each { |path| write(root, path, "x") }
      serial = Alkaid::Search.new(root, pattern: unbounded, workers: 1)
      parallel = Alkaid::Search.new(root, pattern: unbounded, workers: 2)
      assert_equal unbounded.timeout, parallel.instance_variable_get(:@timeout)
      assert_equal 2, serial.run.length
      assert_equal 2, parallel.run.length
    end

    value = [:line, "日本.rb", 1, 0, "file text\n"]
    io = StringIO.new("".b)
    Worker.write_frame(io, value)
    io.rewind
    assert_equal value, Worker.read_frame(io)
    ["", "\0", [12].pack("N") + "short"].each do |bytes|
      assert_raises(EOFError) { Worker.read_frame(StringIO.new(bytes)) }
    end
    [0, Worker::MAX_FRAME_BYTES + 1].each do |size|
      assert_raises(IOError) { Worker.read_frame(StringIO.new([size].pack("N"))) }
    end
    assert_raises(IOError) { Worker.read_frame(StringIO.new([3].pack("N") + "bad")) }
    [nil, [:line, "a", 1, -1, "x", [], []], [:line, "a", 1, 0, "x", ["\xFF"], []], [:matches, [[0, 2], :bad]], [:progress, -1, 0],
     [:batch, 1], [:error, 1], [:unknown]].each do |message|
      assert_raises(IOError) { Worker.validate_message(message) }
    end
  end

  def test_time_limit_grows_with_large_files
    expression = Regexp.new("a", Regexp::IGNORECASE, timeout: 0.25)
    assert_same expression, Worker.expression_for("a" * Worker::TIMEOUT_BYTES, expression)
    large = Worker.expression_for("a" * (Worker::TIMEOUT_BYTES * 3), expression)
    assert_equal [expression, 0.75], [large, large.timeout]
    unbounded = Regexp.new("a", timeout: Float::INFINITY)
    assert_same unbounded, Worker.expression_for("a" * (Worker::TIMEOUT_BYTES * 3), unbounded)
  end

  def test_many_matches_arrive_complete_and_in_order_from_workers
    with_tree do |root|
      %w[a b c].each { |path| write(root, path, "x\nyy\n" * 1_000 + "x" * 1_000) }
      serial, parallel = [1, 3].map { |workers| Alkaid::Search.new(root, pattern: "x", workers: workers).run }
      assert_equal 6_000, serial.length
      assert_equal serial, parallel
      assert_equal serial.first(1_500), Alkaid::Search.new(root, pattern: "x", workers: 3, max_matches: 1_500).run
    end
  end

  def test_the_limits_of_file_size_context_and_matches_of_a_line_are_inclusive
    with_tree do |root|
      lines = Array.new(100) { |index| "#{index}\n" }
      text = [*lines, "x" * 300 + "\n", *lines].join
      %w[a b].each { |path| write(root, path, text) }
      write(root, "empty", "")
      [1, 2].each do |workers|
        matches = Alkaid::Search.new(root, pattern: "x", workers: workers, context: 100, max_file_size: text.bytesize).run
        assert_equal 600, matches.length
        assert_equal [[lines, lines]], matches.map { |match| [match.before, match.after] }.uniq
        assert_empty Alkaid::Search.new(root, pattern: "x", workers: workers, max_file_size: text.bytesize - 1).run
        assert_equal ["empty"], Alkaid::Search.new(root, pattern: /\z/, workers: workers, max_file_size: 0).run.map(&:path)
      end
    end
  end

  def test_worker_configuration_and_match_ranges_are_validated
    with_tree do |root|
      valid = [root, ["a"], "x", 0, 1, nil, 0.25, [1], 0, []]
      assert_same valid, Worker.validate_config(valid)
      [valid[0...-1], valid.dup.tap { |entry| entry[1] = ["../outside"] },
       valid.dup.tap { |entry| entry[4] = Worker::MAX_FILE_BYTES + 1 },
       valid.dup.tap { |entry| entry[7] = [2] },
       valid.dup.tap { |entry| entry[8] = Worker::MAX_CONTEXT + 1 }].each do |config|
        assert_raises(IOError) { Worker.validate_config(config) }
      end

      search = Alkaid::Search.new(root, pattern: "x")
      receive = search.send(:receiver, []) {}
      receive.call([:line, "a", 1, 0, "x", [], []])
      assert_raises(IOError) { receive.call([:matches, [[0, 2]]]) }
    end
  end

  def test_rejects_untrusted_options_and_paths
    with_tree do |root|
      write(root, "one", "x")
      [0, -1, 33, 1.5].each { |workers| assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", workers: workers) } }
      [-1, "10"].each { |size| assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", max_file_size: size) } }
      [0, -1, 1.5].each { |limit| assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", max_matches: limit) } }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: Object.new) }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", regexp: nil) }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", cancelled: Object.new) }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", paths: ["../outside"]).run }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", paths: ["./one"]).run }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", paths: [File.join(root, "one")]).run }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", paths: ["nul\0path"]) }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", paths: ["one/"]).run }
      ["*.rb", [1], ["\xFF"], ["a\0"]].each { |include| assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", include: include) } }
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "\xFF") }
      assert_equal 1, Alkaid::Search.new(root, pattern: "x", workers: 32).run.length
      assert_empty Alkaid::Search.new(root, pattern: "X", workers: 1).run
    end
  end

  def test_dense_and_sparse_matches_report_the_same_lines_as_a_line_by_line_scan
    with_tree do |root|
      text = (["日本 x é x\n", "\n", "ab\r\n", "x"] * 300).each_slice(7).map { |lines| lines.join + "\n" * 3 }.join
      write(root, "a", text)
      [/x/, /é|\r/, /x$/, /^x日/, /^$/].each do |expression|
        offset = 0
        expected = text.each_line.with_index(1).flat_map do |line, number|
          found = line.delete_suffix("\n").to_enum(:scan, expression).map do
            first, last = Regexp.last_match.byteoffset(0)
            ["a", number, offset + first, line, [first...last]]
          end
          offset += line.bytesize
          found
        end
        actual = Alkaid::Search.new(root, pattern: expression, workers: 1).run
        actual = actual.map { |match| [match.path, match.line_number, match.byte_offset, match.line, match.ranges] }
        assert_equal expected, actual, expression.inspect
      end
      ending = Alkaid::Search.new(root, pattern: /\z/, workers: 1).run.first
      assert_equal [text.lines.length + 1, text.bytesize, ""], [ending.line_number, ending.byte_offset, ending.line]
    end
  end

  def test_explicit_paths_that_cannot_be_opened_are_skipped
    with_tree do |root|
      write(root, "file", "needle\n")
      paths = ["file", "file/child"]
      unless Gem.win_platform?
        require "socket"
        # Socket paths are limited to about 100 bytes, less than a temporary directory may take.
        socket = Dir.chdir(root) { UNIXServer.new("socket") }
        File.mkfifo(File.join(root, "pipe"))
        File.symlink("loop", File.join(root, "loop"))
        paths.push("socket", "pipe", "n" * 300, "loop")
      end
      [1, 2].each do |workers|
        search = Alkaid::Search.new(root, pattern: "needle", workers: workers, paths: paths)
        assert_equal ["file"], search.run.map(&:path)
        assert_equal 1, search.progress.files_scanned
      end
    ensure
      socket&.close
    end
  end

  def test_the_root_of_the_file_system_can_be_searched
    with_tree do |root|
      write(root, "file", "needle\n")
      path = File.realpath(File.join(root, "file"))
      top = path[/\A(?:[A-Za-z]:)?\//]
      paths = [path.delete_prefix(top)]
      assert_equal paths, Alkaid::Search.new(top, pattern: "needle", workers: 1, paths: paths).run.map(&:path)
    end
  end

  def test_whole_word_matches_patterns_bounded_by_punctuation_or_comments
    with_tree do |root|
      write(root, "a", "foo(1) xfoo(1) foo()\nA::B ::C :: +é+é\n")
      search = lambda do |pattern, **options|
        Alkaid::Search.new(root, pattern: pattern, whole_word: true, workers: 1, **options).run.map(&:byte_offset)
      end
      assert_equal [15], search.call("foo(")
      assert_equal [30], search.call("::")
      assert_equal [15], search.call("foo()")
      assert_equal [0, 15], search.call(/foo+ # a word/x)
      assert_equal [0, 15], search.call("foo+", regexp: true)
      assert_empty search.call("é+")
    end
  end

  def test_literal_patterns_are_converted_to_utf8
    with_tree do |root|
      write(root, "a", "日本\n")
      pattern = "本".encode(Encoding::Windows_31J)
      assert_equal [3], Alkaid::Search.new(root, pattern: pattern, workers: 1).run.map(&:byte_offset)
      assert_equal [3], Alkaid::Search.new(root, pattern: pattern, regexp: true, workers: 1).run.map(&:byte_offset)
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "本".b) }
    end
  end

  def test_byte_order_mark_is_not_part_of_the_first_line
    with_tree do |root|
      write(root, "a", "\uFEFFfoo\nfoo\n")
      write(root, "b", "\uFEFF")
      [/^foo/, /\Afoo|^foo/].each do |pattern|
        matches = Alkaid::Search.new(root, pattern: pattern, workers: 2).run
        assert_equal [["a", 1, 3, "foo\n", [0...3]], ["a", 2, 7, "foo\n", [0...3]]],
          matches.map { |match| [match.path, match.line_number, match.byte_offset, match.line, match.ranges] }
      end
    end
  end

  def test_files_in_other_encodings_report_offsets_in_the_file
    with_tree do |root|
      text = "\u691C\u7D22 one\n\u7D50\u679C \u691C\u7D22 \u691C\u7D22\n"
      files = {"euc" => text.encode("EUC-JP"), "sjis" => text.encode("Windows-31J"), "utf8" => text,
               "wide" => "\uFEFF#{text}".encode("UTF-16LE"), "wide-be" => "\uFEFF#{text}".encode("UTF-16BE")}
      files.each { |path, bytes| write(root, path, bytes.b) }
      write(root, "binary", "\u691C\u7D22\0")
      write(root, "latin", "r\xE9 \x81".b)
      [1, 3].each do |workers|
        matches = Alkaid::Search.new(root, pattern: "\u691C\u7D22", workers: workers, encodings: %w[UTF-16 EUC-JP Windows-31J]).run
        assert_equal files.keys.product([1, 2, 2]), matches.map { |match| [match.path, match.line_number] }
        assert_equal matches.length, matches.uniq { |match| [match.path, match.byte_offset] }.length
        matches.each do |match|
          encoding = {"euc" => "EUC-JP", "sjis" => "Windows-31J", "wide" => "UTF-16LE", "wide-be" => "UTF-16BE"}.fetch(match.path, "UTF-8")
          needle = "\u691C\u7D22".encode(encoding).b
          assert_equal needle, files[match.path].b.byteslice(match.byte_offset, needle.bytesize)
          assert_equal "\u691C\u7D22", match.line.byteslice(match.ranges.first)
        end
        [[], ["UTF-8"]].each do |encodings|
          assert_equal ["utf8"], Alkaid::Search.new(root, pattern: "\u691C\u7D22", workers: workers, encodings: encodings).run.map(&:path).uniq
        end
      end
    end
    ["UTF-16LE", "ISO-2022-JP", "Emacs-Mule", "nonsense", 1].each do |name|
      assert_raises(ArgumentError) { Alkaid::Search.new(Dir.pwd, pattern: "x", encodings: [name]) }
    end
    assert_raises(ArgumentError) { Alkaid::Search.new(Dir.pwd, pattern: "x", encodings: "UTF-16") }
  end

  def test_context_returns_the_surrounding_lines
    with_tree do |root|
      write(root, "a", "\uFEFFone\n\nthree\r\nfour x x\nfive\nsix")
      write(root, "b", "x\n")
      write(root, "c", "\nx")
      [1, 2].each do |workers|
        matches = Alkaid::Search.new(root, pattern: "x", workers: workers, context: 2, paths: %w[a b c]).run
        expected = [["\n", "three\r\n"], ["five\n", "six"]]
        assert_equal [expected, expected, [["four x x\n", "five\n"], []], [[], []], [["\n"], []]],
          matches.map { |match| [match.before, match.after] }
        assert matches.all? { |match| match.before.frozen? && match.after.frozen? && match.before.all?(&:frozen?) }
      end
      assert_equal [[], []], Alkaid::Search.new(root, pattern: "three").run.first.then { |match| [match.before, match.after] }
      assert_equal [["one\n", "\n"], 8], Alkaid::Search.new(root, pattern: /three\r\nfour/, context: 100).run.first
        .then { |match| [match.before, match.after.join.bytesize] }
      File.binwrite(File.join(root, "c"), "\nfoo\nbar")
      assert_equal ["\n", "foo\n"], Alkaid::Search.new(root, pattern: "bar", context: 4).run.first.before
      write(root, "c", "\n\nfoo")
      assert_equal ["\n", "\n"], Alkaid::Search.new(root, pattern: "foo", context: 4).run.first.before
      [-1, 101, 1.5, nil].each do |context|
        assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", context: context) }
      end
    end
  end

  def test_a_search_in_this_process_stops_at_the_limit_and_counts_what_it_read
    with_tree do |root|
      %w[a b c].each { |path| write(root, path, "\uFEFFx\nxx\n") }
      [1, 2, 3, 4, 5, 200].each do |limit|
        serial, parallel = [1, 3].map { |workers| Alkaid::Search.new(root, pattern: "x", workers: workers, max_matches: limit) }
        result = serial.run

        assert_equal [limit, 9].min, result.length
        assert_equal result, parallel.run
        assert_equal Alkaid::Progress.new(files_scanned: (result.length / 3.0).ceil, bytes_scanned: (result.length / 3.0).ceil * 8, matches: result.length), serial.progress
        assert_equal result, serial.run, "a search can run again"
      end
    end
  end

  def test_an_explicit_path_may_be_a_link_inside_the_root
    skip "links need a privilege on Windows" if Gem.win_platform?
    with_tree do |root|
      write(root, "file", "x\n")
      File.symlink("file", File.join(root, "link"))
      File.symlink(File.expand_path(__FILE__), File.join(root, "outside"))

      assert_equal %w[file link], Alkaid::Search.new(root, pattern: "x", paths: %w[link file], workers: 1).run.map(&:path)
      assert_raises(ArgumentError) { Alkaid::Search.new(root, pattern: "x", paths: %w[outside], workers: 1).run }
    end
  end
end
