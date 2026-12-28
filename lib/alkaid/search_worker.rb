# frozen_string_literal: true

require_relative "regexp_compat"
require_relative "match_data_compat"

module Alkaid
  module SearchWorker
    MAX_FILE_BYTES = 64 << 20
    MAX_FRAME_BYTES = MAX_FILE_BYTES + (64 << 10)
    READ_BYTES = 64 << 10
    MATCH_BATCH = 128
    FRAME_MESSAGES = 256
    FRAME_BYTES = 256 << 10
    FRAME_SECONDS = 0.02
    MAX_CONTEXT = 100
    TIMEOUT_BYTES = 1 << 20
    MAX_TIMEOUT = 3600

    UTF_16_MARKS = {"\xFF\xFE".b => Encoding::UTF_16LE, "\xFE\xFF".b => Encoding::UTF_16BE}.freeze

    module_function

    def check_cancelled(callback)
      raise Cancelled if callback&.call
    end

    def scan(root, paths, expression, max_size, limit, cancelled: nil, batch_sizes: nil, context: 0, encodings: [])
      total = 0
      files_scanned = bytes_scanned = 0
      cursor = 0
      parents = {}
      batches = batch_sizes ? batch_sizes.map { |size| paths.slice(cursor, size).tap { cursor += size } } : [paths]
      batches.each do |batch|
        limited = false
        batch.each do |relative|
          check_cancelled(cancelled)
          read = read_source(root, relative, max_size, cancelled, parents, encodings)
          next unless read

          source, bytes, encoding, mark = read
          files_scanned += 1
          bytes_scanned += bytes
          next unless source

          bom = source.start_with?("\uFEFF") ? 3 : 0
          source = source.byteslice(bom, source.bytesize - bom).freeze
          position = file_offsets(source, encoding, mark) if encoding
          raw = source.b
          line_start = 0
          line_end = next_line_end(raw, line_start)
          line_number = 1
          advance = lambda do |target|
            next if target < line_end || target.zero?
            newline = raw.rindex("\n", target - 1)
            next unless newline && newline >= line_start
            line_number += raw.byteslice(line_start, newline - line_start + 1).count("\n")
            line_start = newline + 1
            line_end = next_line_end(raw, line_start)
          end
          group = nil
          matches = []
          each_match(source, expression_for(source, expression), cancelled) do |match|
            first, last = match.byteoffset(0)
            advance.call(first)
            number = line_number
            offset = line_start
            advance.call(last > first ? last - 1 : first)
            current_group = [number, offset, line_end]
            unless group == current_group
              yield [:matches, matches] unless matches.empty?
              matches = []
              yield [:line, relative, number, bom + offset, source.byteslice(offset, line_end - offset),
                *surrounding_lines(source, raw, offset, line_end, context)]
              group = current_group
            end

            matches << (encoding ? [first - offset, last - offset, position.call(first)] : [first - offset, last - offset])
            total += 1
            if matches.length == MATCH_BATCH || (limit && total >= limit)
              yield [:matches, matches]
              matches = []
            end
            if limit && total >= limit
              limited = true
              break
            end
          end
          yield [:matches, matches] unless matches.empty?
          break if limited
        end
        unless files_scanned.zero?
          yield [:progress, files_scanned, bytes_scanned]
          files_scanned = bytes_scanned = 0
        end
        yield [:batch] if batch_sizes
        return if limited
      end
    end

    # One match may scan the whole file, so the time it may take grows with files over 1 MB.
    def expression_for(source, expression)
      timeout = expression.timeout
      return expression if timeout.nil? || timeout > MAX_TIMEOUT || source.bytesize <= TIMEOUT_BYTES

      Regexp.new(expression.source, expression.options, timeout: timeout * source.bytesize / TIMEOUT_BYTES)
    end

    def read_source(root, relative, max_size, cancelled, parents = {}, encodings = [])
      linked ||= false
      absolute = File.expand_path(relative, root)
      prefix = root.end_with?(File::SEPARATOR) ? root : root + File::SEPARATOR
      raise ArgumentError, "path outside root" unless absolute.start_with?(prefix)

      flags = File::RDONLY
      # Windows defines NONBLOCK as 1, which aliases WRONLY in File.open.
      windows = RUBY_PLATFORM.match?(/mswin|mingw/)
      flags |= File::NONBLOCK unless windows
      nofollow = defined?(File::NOFOLLOW) && !windows
      flags |= File::NOFOLLOW if nofollow
      # Neighboring files share their parent, and only a file that is a link itself needs more.
      real = nofollow && !linked ? real_sibling(absolute, parents) : File.realpath(absolute)
      raise ArgumentError, "path outside root" unless real == root || real.start_with?(prefix)

      File.open(real, flags) do |file|
        file.binmode
        return unless file.stat.file? && file.size <= max_size

        source = +"".b
        binary = nil
        while (chunk = file.read([READ_BYTES, max_size - source.bytesize + 1].min))
          check_cancelled(cancelled)
          source << chunk
          binary = !(encodings.include?("UTF-16") && UTF_16_MARKS.key?(source.byteslice(0, 2))) if binary.nil?
          return [nil, source.bytesize] if source.bytesize > max_size || (binary && chunk.include?("\0"))
        end
        bytes = source.bytesize
        source.force_encoding(Encoding::UTF_8).freeze
        text, encoding, mark = source.valid_encoding? ? source : decode(source, encodings)
        [text, bytes, encoding, mark]
      end
    rescue *UNREADABLE => error
      return if linked || !error.is_a?(Errno::ELOOP)

      linked = true
      retry
    end

    # The text in UTF-8, its encoding, and the size of its byte order mark.
    def decode(source, encodings)
      encodings.each do |name|
        encoding, mark = name == "UTF-16" ? [UTF_16_MARKS[source.byteslice(0, 2).b], 2] : [name, 0]
        next unless encoding

        text = source.byteslice(mark, source.bytesize - mark).force_encoding(encoding)
        return [text.encode(Encoding::UTF_8), text.encoding, mark] if text.valid_encoding?
      rescue EncodingError
        next
      end
      [nil, nil, nil]
    end

    # Converts ascending offsets in the UTF-8 text to offsets in the file.
    def file_offsets(source, encoding, mark)
      known, position = 0, mark
      lambda do |offset|
        position += source.byteslice(known, offset - known).encode(encoding).bytesize
        known = offset
        position
      end
    end

    def real_sibling(absolute, parents)
      parent, name = File.split(absolute)
      unless parents.key?(parent)
        real = File.realpath(parent)
        parents.clear
        parents[parent] = real
      end
      File.join(parents[parent], name)
    end

    def run
      STDIN.binmode
      STDOUT.binmode
      root, paths, source, options, max_size, limit, timeout, batch_sizes, context, encodings = validate_config(read_frame(STDIN))
      expression = Regexp.new(source, options, timeout: timeout)
      messages = []
      bytes = 0
      written = 0.0
      scan(root, paths, expression, max_size, limit, batch_sizes: batch_sizes, context: context,
        encodings: encodings) do |message|
        messages << message
        bytes += message[4].bytesize if message[0] == :line
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        next unless message[0] == :batch || messages.length >= FRAME_MESSAGES || bytes >= FRAME_BYTES ||
          now - written >= FRAME_SECONDS

        write_frame(STDOUT, messages)
        messages = []
        bytes = 0
        written = now
      end
      write_frame(STDOUT, messages << [:done])
    rescue StandardError => error
      message = "#{error.class}: #{error.message}".encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      write_frame(STDOUT, [*messages, [:error, message.byteslice(0, 4093).scrub], [:done]])
    end

    def each_match(source, expression, cancelled)
      position = 0
      while position <= source.bytesize
        check_cancelled(cancelled)
        match = Alkaid.match_from_byte(source, expression, position)
        break unless match

        yield match
        first, last = match.byteoffset(0)
        position = first == last ? last + (source.byteslice(last, 4)[0]&.bytesize || 1) : last
      end
    end

    def surrounding_lines(source, raw, first, last, count)
      before = []
      while before.length < count && first.positive?
        newline = first > 1 ? raw.rindex("\n", first - 2) : nil
        start = newline ? newline + 1 : 0
        before.unshift(source.byteslice(start, first - start))
        first = start
      end
      after = []
      while after.length < count && last < raw.bytesize
        finish = next_line_end(raw, last)
        after << source.byteslice(last, finish - last)
        last = finish
      end
      [before, after]
    end

    def next_line_end(raw, offset)
      newline = raw.index("\n", offset)
      newline ? newline + 1 : raw.bytesize
    end
  end
end

require_relative "search_worker/protocol"
require_relative "search_worker/cancelled"
Alkaid.send(:private_constant, :SearchWorker)
