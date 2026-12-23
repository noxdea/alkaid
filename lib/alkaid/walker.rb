# frozen_string_literal: true

require "set"

module Alkaid
  class Walker
    include Enumerable

    attr_reader :root

    def initialize(root, ignore: nil, follow_symlinks: false, hidden: false, max_depth: nil, cancelled: nil)
      @root = File.realpath(root)
      raise ArgumentError, "root must be a directory" unless File.directory?(@root)
      raise ArgumentError, "ignore must respond to ignored?" if ignore && !ignore.respond_to?(:ignored?)
      raise ArgumentError, "cancelled must respond to call" if cancelled && !cancelled.respond_to?(:call)
      unless [follow_symlinks, hidden].all? { |value| value == true || value == false }
        raise ArgumentError, "traversal flags must be boolean"
      end
      unless max_depth.nil? || (max_depth.is_a?(Integer) && max_depth >= 0)
        raise ArgumentError, "max_depth must be nonnegative"
      end

      @ignore = ignore
      @follow_symlinks = follow_symlinks
      @hidden = hidden
      @max_depth = max_depth
      @cancelled = cancelled
    end

    def each(&block)
      return enum_for(__method__) unless block

      walk("", Set.new, &block)
      self
    end

    private

    def walk(directory, visited, &block)
      return if @cancelled&.call

      names(directory, visited).each do |name|
        return if @cancelled&.call
        next if !name.valid_encoding? || name == ".git" || (!@hidden && name.start_with?("."))

        relative = directory.empty? ? name : File.join(directory, name)
        normalized = File::ALT_SEPARATOR ? relative.tr(File::ALT_SEPARATOR, "/") : relative
        depth = normalized.count("/") + 1
        next if @max_depth && depth > @max_depth

        visit(relative, normalized, depth, visited, &block)
      end
    end

    # Canopus overrides walk and calls this method, so keep its signature.
    def visit(relative, normalized, depth, visited, &block)
      # Yield outside the rescuing helpers, so errors raised by the block reach the caller.
      case kind(relative, normalized)
      when :directory
        walk(relative, visited, &block) unless @max_depth && depth >= @max_depth
      when :file
        yield normalized
      end
    end

    def names(directory, visited)
      path = absolute(directory)
      stat = File.stat(path)
      visited.add?([stat.dev, stat.ino]) ? Dir.children(path).sort : []
    rescue *UNREADABLE
      []
    end

    def kind(relative, normalized)
      path = absolute(relative)
      entry = File.lstat(path)
      if entry.symlink?
        return unless @follow_symlinks
        return unless inside_root?(File.realpath(path))

        entry = File.stat(path)
      end

      return if @ignore&.ignored?(normalized, directory: entry.directory?)

      if entry.directory?
        :directory
      elsif entry.file?
        :file
      end
    rescue *UNREADABLE
      nil
    end

    def absolute(relative) = relative.empty? ? root : File.join(root, relative)

    def inside_root?(path)
      path == root || path.start_with?(root.end_with?(File::SEPARATOR) ? root : root + File::SEPARATOR)
    end
  end
end
