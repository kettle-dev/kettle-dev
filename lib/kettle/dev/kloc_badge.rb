# frozen_string_literal: true

require "json"

module Kettle
  module Dev
    # Computes and updates the README KLOC badge from CHANGELOG coverage
    # summaries or SimpleCov JSON coverage reports.
    #
    # Shared by standalone releases (kettle-release) and monorepo family
    # releases (kettle-family). Guards against zero-line counts so a broken
    # coverage run (0/0 lines) never overwrites a real KLOC badge with 0.000.
    module KlocBadge
      BADGE_PATTERN = /(\[🧮kloc-img\]:\s*https?:\/\/img\.shields\.io\/badge\/KLOC-)(\d+(?:\.\d+)?)(-[^\s]*)/
      CHANGELOG_COVERAGE_PATTERN = /-\s*COVERAGE:\s*.+--\s*\d+\/(\d+)\s+lines/i

      module_function

      # Format a positive line count as a 3-decimal KLOC string (e.g. "2.175").
      # Returns nil when line_count is nil or <= 0.
      #
      # @param line_count [Integer, nil]
      # @return [String, nil]
      def format_kloc(line_count)
        count = line_count.to_i
        return nil unless count > 0

        format("%.3f", count.to_f / 1000.0)
      end

      # Extract a formatted KLOC string from a CHANGELOG version section's
      # COVERAGE line. Returns nil when absent or when the denominator is 0.
      #
      # @param section [String, nil]
      # @return [String, nil]
      def kloc_from_changelog_section(section)
        return nil if section.to_s.empty?

        match = section.to_s.match(CHANGELOG_COVERAGE_PATTERN)
        return nil unless match

        format_kloc(match[1].to_i)
      end

      # Parse a SimpleCov coverage.json file once and return its coverage file
      # map alongside the inferred project root directory, or nil on error.
      #
      # @param coverage_path [String, nil]
      # @return [Array(Hash, String), nil]
      def parse_coverage_json(coverage_path)
        return nil if coverage_path.to_s.empty? || !File.file?(coverage_path)

        data = JSON.parse(File.read(coverage_path))
        return nil unless data.is_a?(Hash)

        files = data["coverage"]
        return nil unless files.is_a?(Hash)

        coverage_root = File.dirname(File.dirname(File.expand_path(coverage_path)))
        [files, coverage_root]
      rescue JSON::ParserError, SystemCallError
        nil
      end

      # Count total relevant (trackable) lines from an already-parsed coverage
      # file map, optionally restricted to files within scope_root.
      #
      # @param files [Hash]
      # @param scope_root [String, nil]
      # @param coverage_root [String, nil]
      # @return [Integer]
      def lines_from_coverage_data(files, scope_root: nil, coverage_root: nil, **_options)
        scoped_root = scope_root.to_s.empty? ? nil : Paths.canonical(scope_root)

        total_lines = 0
        files.each do |file_path, entry|
          next unless entry.is_a?(Hash)
          if scoped_root
            next unless Paths.within?(file_path.to_s, scoped_root, base: coverage_root)
          end

          lines = entry["lines"]
          next unless lines.is_a?(Array)

          total_lines += lines.count { |value| value.is_a?(Integer) }
        end
        total_lines
      end

      # Count total relevant (trackable) lines in a SimpleCov coverage.json
      # file, optionally restricted to files within scope_root.
      # Returns nil when coverage_path does not exist or cannot be parsed.
      #
      # @param coverage_path [String, nil]
      # @param scope_root [String, nil]
      # @return [Integer, nil]
      def lines_from_coverage_json(coverage_path, scope_root: nil, **options)
        parsed = parse_coverage_json(coverage_path)
        return nil unless parsed

        files, coverage_root = parsed
        lines_from_coverage_data(files, scope_root: scope_root, coverage_root: coverage_root, **options)
      end

      # Compute a formatted KLOC string from a SimpleCov coverage.json file,
      # optionally scoped to files under scope_root. Returns nil when missing,
      # invalid, or 0 lines.
      #
      # @param coverage_path [String, nil]
      # @param scope_root [String, nil]
      # @return [String, nil]
      def kloc_from_coverage_json(coverage_path, scope_root: nil, **options)
        lines = lines_from_coverage_json(coverage_path, scope_root: scope_root, **options)
        return nil unless lines

        format_kloc(lines)
      end

      # Rewrite the [🧮kloc-img] badge number in a single file.
      # Returns true when the file was modified, false otherwise.
      #
      # @param path [String, nil]
      # @param kloc_str [String, nil]
      # @return [Boolean]
      def update_file(path, kloc_str)
        return false if path.to_s.empty? || kloc_str.to_s.empty? || !File.file?(path)

        content = File.read(path)
        new_content = content.gsub(BADGE_PATTERN, "\\1#{kloc_str}\\3")
        return false if new_content == content

        File.write(path, new_content)
        true
      end

      # Update README.md (and README.md.example when present) under project_root.
      # Returns the list of modified file paths.
      #
      # @param project_root [String]
      # @param kloc_str [String, nil]
      # @return [Array<String>]
      def update_project_readmes(project_root, kloc_str, **_options)
        return [] if project_root.to_s.empty? || kloc_str.to_s.empty?

        updated = []
        [
          File.join(project_root, "README.md"),
          File.join(project_root, "README.md.example")
        ].each do |path|
          updated << path if update_file(path, kloc_str)
        end
        updated
      end

      # Compute member-scoped KLOC from coverage_path and update README files
      # under project_root. Returns the list of modified file paths.
      #
      # @param project_root [String]
      # @param coverage_path [String]
      # @param scope_root [String, nil]
      # @return [Array<String>]
      def update_from_coverage_json(project_root:, coverage_path:, scope_root: project_root, **options)
        kloc_str = kloc_from_coverage_json(coverage_path, scope_root: scope_root, **options)
        return [] unless kloc_str

        update_project_readmes(project_root, kloc_str, **options)
      end

      # Parse coverage_path once and update README KLOC badges for each
      # member root in member_roots. Returns the list of modified file paths.
      #
      # @param member_roots [Array<String>]
      # @param coverage_path [String]
      # @return [Array<String>]
      def update_members_from_coverage_json(member_roots:, coverage_path:, **options)
        parsed = parse_coverage_json(coverage_path)
        return [] unless parsed

        files, coverage_root = parsed
        updated = []
        Array(member_roots).each do |member_root|
          lines = lines_from_coverage_data(files, scope_root: member_root, coverage_root: coverage_root, **options)
          kloc_str = format_kloc(lines)
          next unless kloc_str

          updated.concat(update_project_readmes(member_root, kloc_str, **options))
        end
        updated
      end
    end
  end
end
