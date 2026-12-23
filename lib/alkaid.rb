# frozen_string_literal: true

require_relative "alkaid/version"

module Alkaid
  class Error < StandardError; end

  # Entries that vanish, are protected or are not regular files are skipped.
  UNREADABLE = [Errno::ENOENT, Errno::EACCES, Errno::EPERM, Errno::ELOOP, Errno::EISDIR, Errno::ENOTDIR,
    Errno::ENAMETOOLONG, Errno::ENXIO, Errno::EOPNOTSUPP].freeze
  private_constant :UNREADABLE

  module Value
    module_function

    def define(*members, **defaults)
      members += defaults.keys
      if defined?(Data)
        return Data.define(*members) { define_method(:initialize) { |**keywords| super(**defaults, **keywords) } }
      end

      Struct.new(*members) do
        members.each { |member| undef_method("#{member}=") }

        define_method(:initialize) do |*values, **keywords|
          if keywords.empty?
            missing = self.class.members.length - values.length
            raise ArgumentError, "wrong number of arguments" unless missing.between?(0, defaults.length)

            super(*values, *defaults.values.last(missing))
          else
            keywords = defaults.merge(keywords)
            raise ArgumentError, "cannot mix positional and keyword arguments" unless values.empty?

            missing = self.class.members - keywords.keys
            unknown = keywords.keys - self.class.members
            raise ArgumentError, "missing keyword: #{missing.first.inspect}" unless missing.empty?
            raise ArgumentError, "unknown keyword: #{unknown.first.inspect}" unless unknown.empty?

            super(*self.class.members.map { |member| keywords.fetch(member) })
          end
          freeze
        end

        def with(**changes)
          return self if changes.empty?

          unknown = changes.keys - self.class.members
          raise ArgumentError, "unknown keyword: #{unknown.first.inspect}" unless unknown.empty?

          self.class.new(**to_h.merge(changes))
        end
      end
    end
  end

  Match = Value.define(:path, :line_number, :byte_offset, :line, :ranges, before: [].freeze, after: [].freeze)
  Progress = Value.define(:files_scanned, :bytes_scanned, :matches)
  private_constant :Value
end

require_relative "alkaid/regexp_compat"
require_relative "alkaid/match_data_compat"
require_relative "alkaid/walker"
require_relative "alkaid/search"
