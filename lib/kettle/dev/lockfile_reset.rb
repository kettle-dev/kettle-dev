# frozen_string_literal: true

require "digest"
require "etc"
require "rbconfig"
require "set"
require "shellwords"
require "fileutils"
require "open3"
require "tmpdir"
require "bundler"
require "ripper"

require_relative "bundler_env_guard"
require_relative "release_graph_contract"

module Kettle
  module Dev
    class LockfileReset
      DEFAULT_DISABLED_ENV = {
        "KETTLE_DEV_DEV" => "false",
        "K_JEM_TEMPLATING" => "false",
        "STRUCTUREDMERGE_DEV" => "false",
        "TREE_SITTER_LANGUAGE_PACK_DEV" => "false",
        "RUBOCOP_LTS_LOCAL" => "false",
        "GALTZO_FLOSS_DEV" => "false",
        "UR_BRAIN_DEV" => "false"
      }.freeze
      RELEASE_LOCKFILES_TARGET = "release-lockfiles"
      SUPPORTED_TARGETS = ["Gemfile.lock", "Appraisal.root.gemfile.lock", RELEASE_LOCKFILES_TARGET].freeze
      UNBUNDLED_ENV_KEYS = (BundlerEnvGuard::RESET_ENV_KEYS + %w[
        RUBYLIB
        RUBYOPT
      ]).freeze

      class << self
        def local_path_remote_lines_from_source(lockfile_source)
          in_path = false
          lockfile_source.each_line.with_index(1).filter_map do |line, index|
            stripped = line.strip
            if stripped.match?(/\A[A-Z][A-Z ]*\z/)
              in_path = stripped == "PATH"
              next
            end
            next unless in_path
            next unless stripped.start_with?("remote:")
            remote = stripped["remote:".length, stripped.length].strip
            next if remote == "."
            next unless local_path_remote?(remote)

            index
          end
        end

        def local_path_remote?(remote)
          return true if remote.start_with?("/", "./", "../", ".\\", "..\\", "\\\\")

          remote.length >= 3 && remote[1] == ":" && ["/", "\\"].include?(remote[2])
        end

        def checksum_entries_from_source(lockfile_source)
          in_checksums = false
          entries = {}
          lockfile_source.each_line do |line|
            stripped = line.chomp
            if stripped == "CHECKSUMS"
              in_checksums = true
              next
            end
            next unless in_checksums
            break if !stripped.empty? && stripped == stripped.upcase && !stripped.start_with?(" ")
            next unless stripped.start_with?("  ")

            parsed = parse_lockfile_spec_line(stripped)
            entries[[parsed.fetch(:name), parsed.fetch(:version)]] = parsed.fetch(:suffix) if parsed
          end
          in_checksums ? entries : nil
        end

        def gem_specs_from_source(lockfile_source)
          registry_gem_specs_from_source(lockfile_source).map { |spec| [spec.fetch(:name), spec.fetch(:version)] }.uniq
        end

        # Like gem_specs_from_source, but attributes each spec to the registry
        # remote of the GEM section it appeared in.
        #
        # Remote attribution matters for detecting locally installed but
        # unpublished versions: a lockfile can carry several GEM sections with
        # different remotes, and "is this version published?" can only be
        # answered against the source that was actually used. Bundler resolves
        # a locally installed spec during an ordinary `bundle install`, so the
        # pinned entry looks exactly like a published one — same GEM section,
        # valid checksum — and only a registry query for that remote reveals
        # the version does not exist there.
        #
        # @return [Array<Hash>] entries of {remote:, name:, version:}
        def registry_gem_specs_from_source(lockfile_source)
          in_gem = false
          in_specs = false
          remote = nil
          specs = []
          lockfile_source.each_line do |line|
            stripped = line.chomp
            if stripped == "GEM"
              in_gem = true
              in_specs = false
              remote = nil
              next
            end
            next unless in_gem
            break if !stripped.empty? && stripped == stripped.upcase && !stripped.start_with?(" ")

            if stripped.start_with?("  remote:")
              remote = stripped.delete_prefix("  remote:").strip
              next
            end
            if stripped == "  specs:"
              in_specs = true
              next
            end
            next unless in_specs
            next unless line.start_with?("    ") && !line.start_with?("      ")

            parsed = parse_lockfile_spec_line(stripped)
            next unless parsed

            specs << {remote: remote, name: parsed.fetch(:name), version: parsed.fetch(:version)}
          end
          specs.uniq
        end

        private

        def parse_lockfile_spec_line(line)
          stripped = line.to_s.strip
          return nil if stripped.empty? || !stripped.include?(" (")

          name, remainder = stripped.split(" (", 2)
          version, suffix = remainder.to_s.split(")", 2)
          return nil if name.to_s.empty? || version.to_s.empty?

          {name: name, version: version, suffix: suffix.to_s.strip}
        end
      end

      def initialize(root:, command_runner:)
        @root = root
        @command_runner = command_runner
        @release_platforms = {}
        @release_graph_contract = ReleaseGraphContract.from_environment(root: root)
      end

      def reset(target, skip_changelog_dependency: false)
        BundlerEnvGuard.warn_unexpected_env!
        clear_gem_source_version_availability_cache!
        paths = lockfile_paths_for(target)
        release_lockfiles = release_lockfiles_target?(target)
        # The selected graph governs both tracked release locks and disposable
        # release-task locks. Registry contracts reject every PATH source;
        # CI-resident monorepo contracts retain only declared contained paths.
        force_full_update = release_lockfiles && (
          release_graph_contract.registry_only? || paths.any? { |path| normalization_needed?(path, strict: true) }
        )
        platforms = release_platforms_for(paths) if force_full_update
        uninstall_unreleased_local_gems(paths) if force_full_update
        paths.each do |path|
          # Re-check existence: in CI the checkout can contain a stale
          # appraisal lock that later steps (or a parallel worker) delete
          # between the lockfile_paths scan and this loop; ENOENT here would
          # abort the whole release pipeline for a file that no longer needs
          # resetting.
          next unless File.file?(path)
          if force_full_update || normalization_needed?(path, strict: release_lockfiles)
            reset_lockfile!(
              path,
              full_update: force_full_update,
              platforms: platforms&.fetch(path),
              skip_changelog_dependency: skip_changelog_dependency,
              update_bundler: force_full_update,
              strict: release_lockfiles
            )
          end
        end
        if force_full_update && uninstall_unreleased_local_gems(paths)
          paths.each do |path|
            reset_lockfile!(
              path,
              full_update: true,
              platforms: platforms.fetch(path),
              skip_changelog_dependency: skip_changelog_dependency,
              update_bundler: true,
              strict: release_lockfiles
            )
          end
        end
        diagnostics = paths.flat_map { |path| diagnostics(path, strict: release_lockfiles) }
        raise Error, validation_message(target, diagnostics) unless diagnostics.empty?

        paths
      end

      def reset_lockfile!(path, full_update: false, platforms: nil, skip_changelog_dependency: false, update_bundler: false, strict: false)
        # Mirrors the reset loop guard: a lockfile that vanished after the
        # scan (CI cleanup of generated appraisal locks) has nothing to
        # normalize; aborting the whole release for it would be wrong.
        return unless File.file?(path)
        gemfile = gemfile_for_lockfile(path)
        unless gemfile && File.file?(gemfile)
          warn("Cannot reset #{display_path(path)} because its Gemfile was not found.")
          return
        end

        with_isolated_gem_paths do |gem_home|
          bootstrap_dirs = install_gemfile_bootstrap_gems!(gemfile: gemfile, lockfile: path, gem_home: gem_home)
          isolated_gem_path = ([gem_home] + bootstrap_dirs).uniq.join(File::PATH_SEPARATOR)
          command = reset_command(
            path: path,
            gemfile: gemfile,
            full_update: full_update,
            platforms: platforms,
            skip_changelog_dependency: skip_changelog_dependency,
            update_bundler: update_bundler,
            isolated_gem_home: gem_home,
            isolated_gem_path: isolated_gem_path,
            strict: strict
          )
          if full_update || has_local_path_remote?(path, strict: strict)
            rebuild_lockfile(path) { command_runner.call(command) }
          else
            command_runner.call(command)
          end
          clear_gem_source_version_availability_cache!
        end
      end

      def reset_command(path:, gemfile:, full_update: false, platforms: nil, skip_changelog_dependency: false, update_bundler: false, isolated_gem_home: nil, isolated_gem_path: nil, strict: false)
        update_gems = (full_update || has_local_path_remote?(path, strict: strict)) ? [] : reset_update_gems(path)
        platforms ||= reset_platforms(path)
        removed_platforms = full_update ? [] : lockfile_platforms(path) - platforms
        env = (strict ? release_normalization_env : normalization_env).merge(
          "BUNDLE_GEMFILE" => gemfile,
          "BUNDLE_LOCKFILE" => path
        )
        if update_bundler
          # Bundler's `update --bundler` restarts itself using its original
          # environment. Preserve this reset's selected bundle across that
          # restart instead of falling back to the member's default Gemfile.
          env["BUNDLER_ORIG_BUNDLE_GEMFILE"] = gemfile
          env["BUNDLER_ORIG_BUNDLE_LOCKFILE"] = path
        end
        env["KETTLE_DEV_SKIP_CHANGELOG_DEPENDENCY"] = "true" if skip_changelog_dependency
        if isolated_gem_home
          env["GEM_HOME"] = isolated_gem_home
          env["GEM_PATH"] = isolated_gem_path || isolated_gem_home
        end
        command_prefix = bundler_command_prefix(env)
        command = +"#{command_prefix} bundle lock"
        # Bundler accepts each platform option once followed by a list. Repeating
        # either option silently keeps only the final occurrence with Bundler 4.
        command << " --remove-platform #{removed_platforms.sort.map { |platform| Shellwords.escape(platform) }.join(" ")}" unless removed_platforms.empty?
        command << " --add-platform #{platforms.map { |platform| Shellwords.escape(platform) }.join(" ")}" unless platforms.empty?
        command << " --update"
        command << " #{update_gems.map { |gem_name| Shellwords.escape(gem_name) }.join(" ")}" unless update_gems.empty?
        # Use `bundle lock --bundler=VERSION` (NOT `bundle update --bundler=...`):
        # `bundle update` installs the entire bundle (including native/Rust gems)
        # into the disposable isolated GEM_HOME, whereas `bundle lock --bundler=`
        # records the exact Bundler version in `BUNDLED WITH` without installing
        # any gems.
        command << " --bundler=#{Shellwords.escape(Bundler::VERSION)}" if update_bundler
        command << " --add-checksums"
        command
      end

      def bundler_command_prefix(env)
        command = +"env"
        UNBUNDLED_ENV_KEYS.each do |key|
          command << " -u #{key}"
        end
        env.each do |key, value|
          command << " #{key}=#{Shellwords.escape(value)}"
        end
        command
      end

      def reset_platforms(path)
        platforms = lockfile_platforms(path)
        platforms = [Gem::Platform.local.to_s] if platforms.empty?
        platforms.reject(&:empty?).sort
      end

      def release_platforms_for(paths)
        paths.each_with_object({}) do |path, platforms|
          platforms[path] = (@release_platforms[path] ||= reset_platforms(path))
        end
      end

      def lockfile_platforms(path)
        in_platforms = false
        safe_lockfile_lines(path).filter_map do |line|
          stripped = line.strip
          if stripped.match?(/\A[A-Z][A-Z ]*\z/)
            in_platforms = stripped == "PLATFORMS"
            next
          end
          next unless in_platforms
          next if stripped.empty?

          stripped
        end
      end

      def reset_update_gems(path)
        (
          path_source_gems(path).to_a |
          path_dependency_gems(path).to_a |
          empty_registry_checksums(path).map(&:first) |
          unreleased_workspace_registry_specs(path).map(&:first)
        ).uniq.sort
      end

      def normalization_needed?(path, strict: false)
        has_local_path_remote?(path, strict: strict) ||
          !empty_registry_checksums(path).empty? ||
          !unreleased_workspace_registry_specs(path).empty? ||
          bundled_with_prerelease?(path) ||
          bundled_with_checksum_mismatch?(path)
      end

      def diagnostics(path, strict: false)
        diagnostics = []
        disallowed_local_path_remote_lines(path).each do |line_number|
          diagnostics << "#{display_path(path)} has local path remote at line #{line_number}"
        end
        empty_registry_checksums(path).each do |name, version, line_number|
          diagnostics << "#{display_path(path)} CHECKSUMS has no sha256 for #{name} #{version} at line #{line_number}"
        end
        unreleased_workspace_registry_specs(path).each do |name, version, line_number|
          diagnostics << "#{display_path(path)} locks local workspace gem #{name} #{version} as a registry gem, but that version is not resolvable from the configured gem source at line #{line_number}"
        end
        if bundled_with_prerelease?(path)
          diagnostics.push("#{display_path(path)} BUNDLED WITH #{bundled_with_version(path)} is a prerelease Bundler; re-lock with a stable Bundler")
        end
        if bundled_with_checksum_mismatch?(path)
          diagnostics.push("#{display_path(path)} BUNDLED WITH #{bundled_with_version(path)} has no matching Bundler checksum")
        end
        diagnostics
      end

      def lockfile_paths
        candidates = [
          File.join(root, "Gemfile.lock"),
          File.join(root, "Appraisal.root.gemfile.lock")
        ]
        candidates.select { |path| File.file?(path) }.sort
      end

      def lockfile_path_for(target)
        paths = lockfile_paths_for(target)
        raise Error, "reset target #{target.inspect} resolves to multiple lockfiles; use lockfile_paths_for" if paths.length != 1

        paths.first
      end

      def lockfile_paths_for(target)
        normalized = target.to_s.strip
        raise Error, "reset requires TARGET" if normalized.empty?
        if release_lockfiles_target?(normalized)
          paths = lockfile_paths
          raise Error, "no release lockfiles found" if paths.empty?

          return paths
        end
        supported = SUPPORTED_TARGETS.reject { |candidate| candidate == RELEASE_LOCKFILES_TARGET }
        match = supported.find { |candidate| candidate.casecmp(normalized).zero? }
        unless match
          raise Error, "reset target #{normalized.inspect} is not supported; supported targets: #{SUPPORTED_TARGETS.join(", ")}"
        end

        [File.join(root, match)]
      end

      def release_lockfiles_target?(target)
        target.to_s.strip.casecmp(RELEASE_LOCKFILES_TARGET).zero?
      end

      def gemfile_for_lockfile(path)
        basename = File.basename(path)
        return File.join(root, "Gemfile") if basename == "Gemfile.lock"

        path.delete_suffix(".lock")
      end

      def normalization_env
        disabled_local_path_env
      end

      # The release graph, not ambient development ENV, decides which local
      # selectors remain active while Bundler normalizes a release lockfile.
      def release_normalization_env
        disabled_local_path_env.merge(release_graph_contract.normalization_environment)
      end

      def disabled_local_path_env
        DEFAULT_DISABLED_ENV.merge(dynamic_local_path_env)
      end

      # Appraisal generation normally uses the release-normalized environment.
      # During family templating it instead needs the caller's deliberately
      # selected local graph so generated Appraisal Gemfiles can resolve
      # unpublished sibling dependencies.
      def appraisal_normalization_env
        env = normalization_env
        return env unless template_local_environment?

        env.reject do |name, _value|
          name == "K_JEM_TEMPLATING" || active_local_path_env?(name)
        end
      end

      def dynamic_local_path_env
        ENV.each_with_object({}) do |(key, value), env|
          next unless key.end_with?("_DEV", "_LOCAL")
          next unless local_path_env_value?(value)
          next if release_graph_contract.selector_env.key?(key)

          env[key] = "false"
        end
      end

      def local_path_env_value?(value)
        text = value.to_s.strip
        return false if text.empty? || text.casecmp("false").zero?
        return true if text.start_with?("/", "./", "../", "~")

        text.include?(File::SEPARATOR)
      end

      def template_local_environment?
        %w[1 true yes on].include?(ENV.fetch("K_JEM_TEMPLATING", "").to_s.strip.downcase)
      end

      def active_local_path_env?(name)
        local_path_env_value?(ENV[name])
      end

      def has_local_path_remote?(path, strict: false)
        paths = disallowed_local_path_remote_lines(path)
        !paths.empty?
      end

      def local_path_remote_lines(path)
        self.class.local_path_remote_lines_from_source(safe_lockfile_lines(path).join)
      end

      attr_reader :release_graph_contract

      def disallowed_local_path_remote_lines(path)
        local_path_remote_lines(path).reject do |line_number|
          allowed_local_path?(local_path_remote_at(path, line_number))
        end
      end

      def local_path_remote_at(path, line_number)
        safe_lockfile_lines(path)[line_number - 1].to_s.split("remote:", 2).last.to_s.strip
      end

      def allowed_local_path?(path)
        release_graph_contract.allowed_path?(path)
      end

      def canonical_path(path)
        expanded = File.expand_path(path, root)
        File.realpath(expanded)
      rescue Errno::ENOENT
        expanded
      end

      def empty_registry_checksums(path)
        non_registry_gems = non_registry_source_gems(path) | path_dependency_gems(path)
        in_checksums = false
        entries = safe_lockfile_lines(path).filter_map.with_index(1) do |line, index|
          stripped = line.strip
          if stripped == "CHECKSUMS"
            in_checksums = true
            next
          end
          next unless in_checksums
          next if stripped.empty?
          next if stripped == "BUNDLED WITH"

          match = stripped.match(/\A([A-Za-z0-9_.-]+) \(([^)]+)\)(?:\s+(sha256=.*))?\z/)
          next unless match

          name = match[1]
          checksum = match[3].to_s
          next unless checksum.empty?
          next if non_registry_gems.include?(name)

          [name, match[2], index]
        end
        return [] unless has_any_sha_checksum?(path)

        entries
      end

      def unreleased_workspace_registry_specs(path)
        local_names = local_workspace_gem_names
        return [] if local_names.empty?

        source_urls = registry_source_urls(path)
        registry_specs_with_lines(path).filter_map do |name, version, line_number|
          next unless local_names.include?(name)
          next if gem_source_version_available?(name, version, source_urls)

          [name, version, line_number]
        end
      end

      def has_any_sha_checksum?(path)
        in_checksums = false
        safe_lockfile_lines(path).any? do |line|
          stripped = line.strip
          if stripped == "CHECKSUMS"
            in_checksums = true
            next false
          end
          next false unless in_checksums

          stripped.include?("sha256=")
        end
      end

      # A release reset updates both `BUNDLED WITH` and CHECKSUMS. When a
      # nested tool leaked its Bundler into a member lockfile, a later cleanup
      # can otherwise replace only the checksum entry and leave an impossible
      # lockfile behind. Only flag a mismatch when the lockfile already tracks
      # Bundler in CHECKSUMS, preserving older lockfiles that lack that entry.
      def bundled_with_checksum_mismatch?(path)
        version = bundled_with_version(path)
        return false if version.empty?

        checksums = self.class.checksum_entries_from_source(safe_lockfile_lines(path).join)
        return false unless checksums&.keys&.any? { |name, _checksum_version| name == "bundler" }

        !checksums.key?(["bundler", version])
      end

      def bundled_with_version(path)
        lines = safe_lockfile_lines(path)
        marker = lines.index { |line| line.strip == "BUNDLED WITH" }
        return "" unless marker

        lines[marker.succ..-1].each do |line|
          version = line.strip
          return version unless version.empty?
        end
        ""
      end

      # A lockfile pinned to a prerelease Bundler re-infects every machine that
      # runs bundle install against it: Bundler auto-installs the locked version
      # (including betas) before doing anything else. Treat it as drift and let
      # the reset re-lock with the currently running stable Bundler.
      def bundled_with_prerelease?(path)
        version = bundled_with_version(path)
        return false if version.empty?

        Gem::Version.new(version).prerelease?
      rescue ArgumentError
        false
      end

      def path_source_gems(path)
        lockfile_parser(path).specs.each_with_object(Set.new) do |spec, gems|
          source = spec.source
          gems << spec.name if path_source?(source) && !self_path_source?(source)
        end
      end

      def non_registry_source_gems(path)
        lockfile_parser(path).specs.each_with_object(Set.new) do |spec, gems|
          gems << spec.name unless registry_source?(spec.source)
        end
      end

      def path_dependency_gems(path)
        lockfile_parser(path).dependencies.each_value.each_with_object(Set.new) do |dependency, gems|
          source = dependency.source
          gems << dependency.name if path_source?(source) && !self_path_source?(source)
        end
      end

      def display_path(path)
        Kettle::Dev.display_path(path)
      end

      private

      attr_reader :root, :command_runner

      def with_isolated_gem_paths
        base = File.join(root, "tmp", "kettle-reset")
        FileUtils.mkdir_p(base)
        Dir.mktmpdir("gem-home-", base) do |gem_home|
          yield(gem_home)
        end
      end

      # Bundler evaluates a Gemfile and its static eval_gemfile inputs before it
      # resolves declared gems. Install only literal bootstrap requires into a
      # versioned, flock-guarded XDG cache keyed by Ruby ABI, gem name, version,
      # and source so parallel family releases compile native bootstrap deps
      # (e.g., structuredmerge-core via nomono) once instead of N times concurrently,
      # while keeping Bundler isolated from the host Ruby's Gem.path.
      def install_gemfile_bootstrap_gems!(gemfile:, lockfile:, gem_home:)
        bootstrap_dirs = []
        gemfile_bootstrap_gems(gemfile).each do |name, required_by_root_gemfile|
          version = locked_registry_gem_version(lockfile, name)
          source_url = registry_source_urls(lockfile).first
          needs_install = required_by_root_gemfile || (version && source_url)
          next unless needs_install

          if !version || !source_url
            raise Error, "Cannot isolate Gemfile bootstrap #{name.inspect}: #{display_path(lockfile)} does not lock it from a registry source"
          end

          cache_dir = bootstrap_cache_dir(name: name, version: version, source_url: source_url)
          ensure_bootstrap_gem_installed!(name: name, version: version, source_url: source_url, cache_dir: cache_dir)
          bootstrap_dirs << cache_dir
        end
        bootstrap_dirs
      end

      def bootstrap_cache_root
        override = ENV["KETTLE_DEV_RESET_BOOTSTRAP_CACHE"].to_s.strip
        return override unless override.empty?

        xdg_cache = ENV["XDG_CACHE_HOME"].to_s.strip
        base = xdg_cache.empty? ? File.join(Dir.home, ".cache") : xdg_cache
        File.join(base, "kettle-dev", "reset-bootstrap")
      end

      def bootstrap_cache_dir(name:, version:, source_url:)
        ruby_abi = "#{RUBY_ENGINE}-#{RbConfig::CONFIG["ruby_version"]}-#{RUBY_PLATFORM}"
        source_digest = Digest::SHA256.hexdigest(source_url.to_s)[0, 12]
        File.join(bootstrap_cache_root, ruby_abi, "#{name}-#{version}-#{source_digest}")
      end

      def ensure_bootstrap_gem_installed!(name:, version:, source_url:, cache_dir:)
        ready_stamp = File.join(cache_dir, ".ready")
        return if File.file?(ready_stamp)

        FileUtils.mkdir_p(File.dirname(cache_dir))
        lock_path = "#{cache_dir}.lock"
        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock_file|
          lock_file.flock(File::LOCK_EX)
          next if File.file?(ready_stamp)

          FileUtils.mkdir_p(cache_dir)
          command_runner.call(bootstrap_gem_install_command(name, version, source_url, cache_dir))
          File.write(ready_stamp, "#{name} #{version}\n")
        end
      end

      def bootstrap_cargo_build_jobs
        explicit = ENV["CARGO_BUILD_JOBS"].to_s.strip
        return explicit unless explicit.empty?

        (Etc.nprocessors / 4).clamp(2, 4).to_s
      rescue
        "2"
      end

      def gemfile_bootstrap_gems(gemfile)
        gemfile_source_paths(gemfile).each_with_index.each_with_object({}) do |(path, index), gems|
          source = File.file?(path) ? File.read(path) : ""
          calls = require_calls_from_ripper(Ripper.sexp(source))
          calls.filter_map { |method_name, argument| bootstrap_gem_name(method_name, argument) }.each do |name|
            gems[name] = gems.fetch(name, false) || index.zero?
          end
        end
      end

      def gemfile_source_paths(gemfile, seen = Set.new)
        path = File.expand_path(gemfile)
        return [] if seen.include?(path) || !File.file?(path)

        seen << path
        calls = require_calls_from_ripper(Ripper.sexp(File.read(path)))
        nested_paths = calls.filter_map do |method_name, argument|
          next unless method_name == "eval_gemfile" && argument

          File.expand_path(argument, File.dirname(path))
        end
        [path, *nested_paths.flat_map { |nested_path| gemfile_source_paths(nested_path, seen) }]
      end

      def require_calls_from_ripper(node, calls = [])
        return calls unless node.is_a?(Array)

        case node.first
        when :command
          calls << [node.dig(1, 1), string_literal_value(node[2])]
        when :method_add_arg
          calls << [node.dig(1, 1, 1), string_literal_value(node[2])]
        end
        node.each { |child| require_calls_from_ripper(child, calls) if child.is_a?(Array) }
        calls
      end

      def string_literal_value(node)
        return unless node.is_a?(Array)

        parts = []
        collect_string_content(node, parts)
        parts.join unless parts.empty?
      end

      def collect_string_content(node, parts)
        return unless node.is_a?(Array)

        parts << node[1] if node.first == :@tstring_content
        node.each { |child| collect_string_content(child, parts) if child.is_a?(Array) }
      end

      def bootstrap_gem_name(method_name, argument)
        return unless method_name == "require" && argument == "nomono/bundler"

        "nomono"
      end

      def locked_registry_gem_version(lockfile, name)
        lockfile_parser(lockfile).specs.find do |spec|
          spec.name == name && registry_source?(spec.source)
        end&.version&.to_s
      end

      def bootstrap_gem_install_command(name, version, source_url, gem_home)
        env = unbundled_env.merge(
          "GEM_HOME" => gem_home,
          "GEM_PATH" => gem_home,
          "CARGO_BUILD_JOBS" => bootstrap_cargo_build_jobs
        )
        command = +"env"
        env.each do |key, value|
          assignment = value.nil? ? " -u #{key}" : " #{key}=#{Shellwords.escape(value)}"
          command << assignment
        end
        command << " gem install #{Shellwords.escape(name)}"
        command << " -v #{Shellwords.escape("= #{version}")}"
        command << " --source #{Shellwords.escape(source_url)} --clear-sources --no-document"
        command << " --install-dir #{Shellwords.escape(gem_home)}"
        command
      end

      def lockfile_parser(path)
        # Bundler validates checksum digest syntax while parsing, but this class
        # only needs Bundler's source model here. Keep checksum diagnostics in
        # the line scanner below so malformed or empty checksum entries can be
        # reported without breaking source classification.
        Bundler::LockfileParser.new(lockfile_source_content(path))
      end

      def lockfile_source_content(path)
        in_checksums = false
        safe_lockfile_lines(path).filter_map do |line|
          stripped = line.strip
          if stripped == "CHECKSUMS"
            in_checksums = true
            next
          end
          if in_checksums && stripped.match?(/\A[A-Z][A-Z ]*\z/)
            in_checksums = false
          end
          next if in_checksums

          line
        end.join
      end

      def path_source?(source)
        source.instance_of?(::Bundler::Source::Path)
      end

      def registry_source?(source)
        source.instance_of?(::Bundler::Source::Rubygems)
      end

      def self_path_source?(source)
        path_source?(source) && source.path.to_s == "."
      end

      def rebuild_lockfile(path)
        backup = backup_path_for(path)
        FileUtils.mkdir_p(File.dirname(backup))
        # TOCTOU: the target can vanish between the scan/entry guard and this
        # copy (CI cleanup of generated appraisal lockfiles mid-process).
        # Nothing to preserve in that case — yield so the rebuild writes a
        # fresh lockfile, and skip the backup restore entirely.
        existed = File.file?(path)
        FileUtils.cp(path, backup) if existed
        FileUtils.rm_f(path)
        yield
        FileUtils.mv(backup, path, force: true) if existed && !File.file?(path)
        FileUtils.rm_f(backup)
      rescue
        FileUtils.mv(backup, path, force: true) if existed && File.file?(backup)
        raise
      end

      def backup_path_for(path)
        backup_dir = File.join(root, "tmp", "kettle-reset")
        "#{File.join(backup_dir, File.basename(path))}.#{Process.pid}.bak"
      end

      def uninstall_unreleased_local_gems(paths)
        local_names = local_workspace_gem_names
        return false if local_names.empty?

        uninstalled = false
        locked_registry_specs(paths).each do |name, version|
          next unless local_names.include?(name)
          next unless locally_installed?(name, version)
          next if gem_source_version_available?(name, version, source_urls_for_lockfiles(paths))

          uninstall_unreleased_local_gem(name, version)
          uninstalled = true
        end
        uninstalled
      end

      def uninstall_unreleased_local_gem(name, version)
        command_runner.call(uninstall_command(name, version))
      rescue => error
        # Family release waves can ask several member processes to remove the same
        # unreleased sibling version. If another process won that race, the reset
        # goal is already satisfied; otherwise keep the original uninstall failure.
        raise error if locally_installed?(name, version)
      end

      def locked_registry_specs(paths)
        paths.flat_map { |path| registry_specs(path) }.uniq.sort
      end

      def registry_specs(path)
        registry_specs_with_lines(path).map { |name, version, _line_number| [name, version] }
      end

      # Single read path for lockfile contents: a generated appraisal lock
      # can vanish between the lockfile_paths scan and any read (CI workers
      # create and clean up locks in the repo root mid-process). Every reader
      # in this class goes through here and treats absence as an empty file
      # so a deleted ghost lock degrades to "nothing to do" instead of
      # crashing the release pipeline with Errno::ENOENT.
      def safe_lockfile_lines(path)
        return [].freeze unless File.file?(path)
        File.readlines(path)
      end

      def registry_specs_with_lines(path)
        specs = []
        in_gem = false
        in_specs = false
        safe_lockfile_lines(path).each.with_index(1) do |line, line_number|
          stripped = line.chomp
          if stripped == "GEM"
            in_gem = true
            in_specs = false
            next
          end
          next unless in_gem
          break if !stripped.empty? && stripped == stripped.upcase && !stripped.start_with?(" ")

          if stripped == "  specs:"
            in_specs = true
            next
          end
          next unless in_specs

          match = stripped.match(/\A    ([A-Za-z0-9_.-]+) \(([^)]+)\)/)
          specs << [match[1], match[2], line_number] if match
        end
        specs
      end

      def locally_installed?(name, version)
        _stdout, _stderr, status = Open3.capture3(
          unbundled_env,
          "gem",
          "specification",
          name,
          "--version",
          version.to_s,
          "--local"
        )
        status.success?
      rescue SystemCallError
        false
      end

      def unbundled_env
        UNBUNDLED_ENV_KEYS.each_with_object({}) do |key, env|
          env[key] = nil
        end
      end

      def gem_source_version_available?(name, version, source_urls)
        urls = Array(source_urls).compact.uniq
        return false if urls.empty?

        urls.any? { |source_url| bundler_inline_version_available?(name, version, source_url) }
      end

      def bundler_inline_version_available?(name, version, source_url)
        @gem_source_version_available ||= {}
        cache_key = [source_url, name, version]
        return @gem_source_version_available[cache_key] if @gem_source_version_available.key?(cache_key)

        @gem_source_version_available[cache_key] = GemSourceProbe.new(source_url: source_url).available?(name, version)
      end

      def clear_gem_source_version_availability_cache!
        @gem_source_version_available = {}
      end

      def source_urls_for_lockfiles(paths)
        paths.flat_map { |path| registry_source_urls(path) }.uniq
      end

      def registry_source_urls(path)
        urls = []
        in_gem = false
        safe_lockfile_lines(path).each do |line|
          stripped = line.strip
          if stripped == "GEM"
            in_gem = true
            next
          end
          if stripped.match?(/\A[A-Z][A-Z ]*\z/)
            in_gem = stripped == "GEM"
            next
          end
          next unless in_gem && stripped.start_with?("remote:")

          urls << stripped.delete_prefix("remote:").strip
        end
        urls
      end

      def uninstall_command(name, version)
        command = +"env"
        UNBUNDLED_ENV_KEYS.each do |key|
          command << " -u #{key}"
        end
        command << " gem uninstall #{Shellwords.escape(name)} -v #{Shellwords.escape(version)} -x -I"
        command
      end

      def local_workspace_gem_names
        paths = dynamic_local_path_env.keys.filter_map do |key|
          value = ENV[key].to_s.strip
          value unless value.empty?
        end
        paths << File.expand_path("..", root)
        paths.each_with_object(Set.new) do |path, names|
          next unless File.directory?(path)

          workspace_children(path).each do |child|
            next unless directory?(child)

            child_gemspecs(child).each do |gemspec|
              names << File.basename(gemspec, ".gemspec")
            end
          end
        end
      end

      def workspace_children(path)
        Dir.entries(path).reject { |child| child == "." || child == ".." }.map { |child| File.join(path, child) }
      rescue SystemCallError
        []
      end

      # A sibling the process may not read (macOS protects
      # $TMPDIR/TemporaryItems) is not a workspace gem; same rescue as
      # workspace_children and directory?.
      def child_gemspecs(child)
        Dir[File.join(child, "*.gemspec")]
      rescue SystemCallError
        []
      end

      def directory?(path)
        File.stat(path).directory?
      rescue SystemCallError
        false
      end

      def validation_message(target, diagnostics)
        <<~MSG
          Reset #{target} failed validation:
          #{diagnostics.map { |diagnostic| "  - #{diagnostic}" }.join("\n")}
        MSG
      end
    end
  end
end
