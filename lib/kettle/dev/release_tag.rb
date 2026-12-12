# frozen_string_literal: true

require "open3"

module Kettle
  module Dev
    # The single release-tag contract shared by publication, local tagging,
    # GitHub release creation/backfill, changelog links, and Bundler's
    # `rake release` (via its tag prefix).
    #
    # * Standalone gem (project root is the git toplevel): `v<version>`.
    # * Independently versioned monorepo member (project root is nested below
    #   the git toplevel): `<gem-name>-v<version>`, so it never collides with
    #   the family's shared `v<version>`.
    #
    # `KETTLE_RELEASE_TAG_NAMESPACE` overrides detection: a namespace (e.g.
    # `kettle-jem`), `none` to force plain `v<version>`, or `auto` (default).
    module ReleaseTag
      NAMESPACE_ENV = "KETTLE_RELEASE_TAG_NAMESPACE"

      # Matches `spec.name = "x"` for any gemspec block variable (`spec`, `s`, `gem`, ...).
      GEMSPEC_NAME_PATTERN = /\b\w+\.name\s*=\s*(["'])([^"']+)\1/

      module_function

      # @return [String, nil] namespace, or nil for the plain `v<version>` tag
      def namespace(root:, gem_name:, env: ENV)
        setting = env.fetch(NAMESPACE_ENV, "").to_s.strip
        return nil if setting.casecmp?("none")
        return setting unless setting.empty? || setting.casecmp?("auto")

        name = gem_name.to_s.strip
        (!name.empty? && nested_in_repository?(root)) ? name : nil
      end

      # @return [String] e.g. "v1.2.3" or "kettle-jem-v1.2.3"
      def for_version(version, root:, gem_name:, env: ENV)
        ns = namespace(root: root, gem_name: gem_name, env: env)
        "#{ns && "#{ns}-"}v#{version.to_s.delete_prefix("v")}"
      end

      # Prefix for Bundler::GemHelper#tag_prefix (it appends "v<version>").
      def bundler_prefix(root:, gem_name:, env: ENV)
        ns = namespace(root: root, gem_name: gem_name, env: env)
        ns ? "#{ns}-" : ""
      end

      # Tags that may identify a version in existing history, contract tag first.
      # Standalone and historical `v<version>` / bare `<version>` tags stay valid.
      def candidates(version, root:, gem_name:, env: ENV)
        v = version.to_s.delete_prefix("v")
        [for_version(v, root: root, gem_name: gem_name, env: env), "v#{v}", v].uniq
      end

      def nested_in_repository?(root)
        top, status = Open3.capture2("git", "rev-parse", "--show-toplevel", chdir: root.to_s, err: File::NULL)
        return false unless status.success?

        File.realpath(top.strip) != File.realpath(root.to_s)
      rescue SystemCallError
        false
      end

      # @return [String, nil] commit sha the local tag points at
      def commit_for(tag, root:)
        out, status = Open3.capture2("git", "rev-parse", "-q", "--verify", "refs/tags/#{tag}^{commit}", chdir: root.to_s, err: File::NULL)
        status.success? ? out.strip : nil
      rescue SystemCallError
        nil
      end

      def head_commit(root:)
        out, status = Open3.capture2("git", "rev-parse", "HEAD", chdir: root.to_s, err: File::NULL)
        status.success? ? out.strip : nil
      rescue SystemCallError
        nil
      end

      # Abort-worthy message when an existing tag points somewhere other than HEAD, else nil.
      def mismatch_message(tag, root:)
        tagged = commit_for(tag, root: root)
        head = head_commit(root: root)
        return nil if tagged.nil? || head.nil? || tagged == head

        "Existing tag #{tag} points to #{tagged[0, 12]}, not release commit #{head[0, 12]}; refusing to release."
      end
    end
  end
end
