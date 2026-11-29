require "optparse"
require "fileutils"
require "json"
require "net/http"
require "uri"
require "yaml"

module Kettle
  module Dev
    # CLI to normalize git remotes across GitHub, GitLab, and Codeberg.
    # - Defaults: origin=github, protocol=ssh, gitlab remote name=gl, codeberg remote name=cb
    # - Creates/aligns remotes and an 'all' remote that pulls only from origin, pushes to all
    #
    # Usage:
    #   kettle-dvcs [options] [ORG] [REPO]
    #
    # Options:
    #   --origin [github|gitlab|codeberg]   Choose which forge is origin (default: github)
    #   --protocol [ssh|https]              Use git+ssh or HTTPS URLs (default: ssh)
    #   --gitlab-name NAME                  Remote name for GitLab (default: gl)
    #   --codeberg-name NAME                Remote name for Codeberg (default: cb)
    #   --create                            Create missing mirrors (GitLab via push-to-create,
    #                                       Codeberg via API with CB_TOKEN) when fetch fails
    #   --force                             Accept defaults; non-interactive
    #
    # Behavior:
    # - Aligns or creates remotes for github, gitlab, and codeberg with consistent org/repo and protocol
    # - Renames existing remotes to match chosen naming scheme when URLs already match
    # - Creates an "all" remote that fetches from origin only and pushes to all three forges
    # - Attempts to fetch from each forge to determine availability and writes the
    #   per-forge state to .kettle/forges.yml, which kettle-jem renders into the
    #   README forge badges and Federated DVCS table
    #
    # Examples:
    #   Non-interactive run with defaults (origin: github, protocol: ssh)
    #   kettle-dvcs --force my-org my-repo
    #
    #   Use GitLab as origin and HTTPS URLs
    #   kettle-dvcs --origin gitlab --protocol https my-org my-repo
    class DvcsCLI
      DEFAULTS = {
        origin: "github",
        protocol: "ssh",
        gh_name: "gh",
        gl_name: "gl",
        cb_name: "cb",
        force: false,
        status: false,
        create: false
      }.freeze
      FORGE_MIGRATION_TOOLS = {
        github: "https://github.com/new/import",
        gitlab: "https://gitlab.com/projects/new#import_project",
        codeberg: "https://codeberg.org/repo/migrate"
      }.freeze
      FORGES = %i[github gitlab codeberg].freeze
      FORGES_STATE_PATH = ".kettle/forges.yml"

      # Create the CLI with argv-like arguments
      # @param argv [Array<String>] the command-line arguments (without program name)
      def initialize(argv)
        @argv = argv
        @opts = DEFAULTS.dup
      end

      # Execute the CLI command.
      # Aligns remotes, configures the `all` remote, prints remotes, attempts fetches,
      # and updates README federation status accordingly.
      # @return [Integer] exit status code (0 on success; may abort with non-zero)
      def run!
        parse!
        git = ensure_git_adapter!

        if @opts[:status]
          # Status mode: no working tree mutation beyond fetch. Don't require clean tree.
          _, _ = resolve_org_repo(git)
          names = remote_names
          branch = detect_default_branch!(git)
          say("Fetching all remotes for status...")
          # Fetch origin first to ensure origin/<branch> is up to date
          git.fetch(names[:origin]) if names[:origin]
          %i[github gitlab codeberg].each do |forge|
            r = names[forge]
            next unless r && r != names[:origin]

            git.fetch(r)
          end
          show_status!(git, names, branch)
          show_local_vs_origin!(git, branch)
          return 0
        end

        abort!("Working tree is not clean; commit or stash changes before proceeding") unless git.clean?

        org, repo = resolve_org_repo(git)

        names = remote_names
        urls = forge_urls(org, repo)

        # Ensure remotes exist and have desired names/urls
        ensure_remote_alignment!(git, names[:origin], urls[@opts[:origin].to_sym])
        ensure_remote_alignment!(git, names[:github], urls[:github]) if names[:github] && names[:github] != names[:origin]
        ensure_remote_alignment!(git, names[:gitlab], urls[:gitlab]) if names[:gitlab]
        ensure_remote_alignment!(git, names[:codeberg], urls[:codeberg]) if names[:codeberg]

        # Configure "all" remote: fetch only from origin, push to all three
        configure_all_remote!(git, names, urls)

        say("Remotes normalized. Origin: #{names[:origin]} (#{urls[@opts[:origin].to_sym]})")
        show_remotes!(git)
        fetch_results = attempt_fetches!(git, names)
        fetch_results = create_missing_mirrors!(git, names, org, repo, fetch_results) if @opts[:create]
        write_forge_state!(fetch_results)
        print_import_links(fetch_results)
        0
      end

      private

      # Determine default branch to compare against. Prefer 'main', fallback to 'master'.
      # Uses origin to check existence.
      def detect_default_branch!(git)
        _out, ok = git.capture(["rev-parse", "--verify", "origin/main"])
        return "main" if ok

        _out2, ok2 = git.capture(["rev-parse", "--verify", "origin/master"])
        return "master" if ok2

        # Default to main if neither verifies
        "main"
      end

      # Show ahead/behind status for each configured forge remote relative to origin/<branch>
      def show_status!(git, names, branch)
        base = "origin/#{branch}"
        say("\nRemote status relative to #{base}:")
        existing = Array(git.remotes)
        {
          github: names[:github],
          gitlab: names[:gitlab],
          codeberg: names[:codeberg]
        }.each do |forge, remote|
          next unless remote
          next if remote == names[:origin]
          next unless existing.include?(remote)

          ref = "#{remote}/#{branch}"
          out, ok = git.capture(["rev-list", "--left-right", "--count", "#{base}...#{ref}"])
          if ok && !out.to_s.strip.empty?
            parts = out.strip.split(/\s+/)
            left = parts[0].to_i
            right = parts[1].to_i
            # left = commits only in base (origin) => remote is behind by left
            # right = commits only in remote => remote is ahead by right
            if left.zero? && right.zero?
              say("  - #{forge} (#{remote}): in sync")
            else
              ahead_emoji = right.zero? ? "✅️" : "🔴"
              say("  - #{forge} (#{remote}): #{ahead_emoji} ahead by #{right}, behind by #{left}")
            end
          else
            say("  - #{forge} (#{remote}): no data (branch missing?)")
          end
        end
      end

      # Show local working copy status relative to origin/<branch>
      def show_local_vs_origin!(git, branch)
        base = "origin/#{branch}"
        # Compare local HEAD to origin/<branch>
        out, ok = git.capture(["rev-list", "--left-right", "--count", "HEAD...#{base}"])
        say("\nLocal status relative to #{base}:")
        if ok && !out.to_s.strip.empty?
          parts = out.strip.split(/\s+/)
          left = parts[0].to_i
          right = parts[1].to_i
          # left = commits only in HEAD => local ahead by left
          # right = commits only in origin => local behind by right
          if left.zero? && right.zero?
            say("  - local (HEAD): in sync")
          else
            ahead_emoji = left.zero? ? "✅️" : "🔴"
            say("  - local (HEAD): #{ahead_emoji} ahead by #{left}, behind by #{right}")
          end
        else
          say("  - local (HEAD): no data (branch missing?)")
        end
      end

      def parse!
        parser = OptionParser.new do |o|
          o.banner = "Usage: kettle-dvcs [options] [ORG] [REPO]"
          o.on("--origin NAME", %w[github gitlab codeberg], "Choose origin forge (default: github)") { |v| @opts[:origin] = v }
          o.on("--protocol NAME", %w[ssh https], "Protocol (default: ssh)") { |v| @opts[:protocol] = v }
          o.on("--github-name NAME", "Remote name for GitHub when not origin (default: gh)") { |v| @opts[:gh_name] = v }
          o.on("--gitlab-name NAME", "Remote name for GitLab (default: gl)") { |v| @opts[:gl_name] = v }
          o.on("--codeberg-name NAME", "Remote name for Codeberg (default: cb)") { |v| @opts[:cb_name] = v }
          o.on("--status", "Fetch remotes and show ahead/behind relative to origin/main") { @opts[:status] = true }
          o.on("--create", "Create missing mirrors (GitLab via push-to-create, Codeberg via API) when fetch fails") { @opts[:create] = true }
          o.on("--force", "Accept defaults; non-interactive") { @opts[:force] = true }
          o.on("-h", "--help", "Show help") {
            puts o
            Kettle::Dev::ExitAdapter.exit(0)
          }
        end
        rest = parser.parse(@argv)
        @opts[:org] = rest[0] if rest[0]
        @opts[:repo] = rest[1] if rest[1]

        unless %w[github gitlab codeberg].include?(@opts[:origin])
          abort!("Invalid origin: #{@opts[:origin]}")
        end
      end

      def ensure_git_adapter!
        unless defined?(Kettle::Dev::GitAdapter)
          abort!("Kettle::Dev::GitAdapter is required and not available")
        end
        Kettle::Dev::GitAdapter.new
      end

      def remote_names
        {
          origin: "origin",
          github: (@opts[:origin] == "github") ? "origin" : @opts[:gh_name],
          gitlab: (@opts[:origin] == "gitlab") ? "origin" : @opts[:gl_name],
          codeberg: (@opts[:origin] == "codeberg") ? "origin" : @opts[:cb_name],
          all: "all"
        }
      end

      def forge_urls(org, repo)
        case @opts[:protocol]
        when "ssh"
          {
            github: "git@github.com:#{org}/#{repo}.git",
            gitlab: "git@gitlab.com:#{org}/#{repo}.git",
            codeberg: "git@codeberg.org:#{org}/#{repo}.git"
          }
        else # https
          {
            github: "https://github.com/#{org}/#{repo}.git",
            gitlab: "https://gitlab.com/#{org}/#{repo}.git",
            codeberg: "https://codeberg.org/#{org}/#{repo}.git"
          }
        end
      end

      def resolve_org_repo(git)
        org = @opts[:org]
        repo = @opts[:repo]
        if org && repo
          return [org, repo]
        end

        # Try to infer from any existing remote url
        urls = git.remotes_with_urls
        sample = urls["origin"] || urls.values.first
        if sample && sample =~ %r{[:/](?<org>[^/]+)/(?<repo>[^/]+?)(?:\.git)?$}
          org ||= Regexp.last_match(:org)
          repo ||= Regexp.last_match(:repo)
        end
        if !org || !repo
          if @opts[:force]
            abort!("ORG and REPO could not be inferred; supply them or ensure an existing remote URL")
          else
            org = prompt("Organization name", default: org)
            repo = prompt("Repository name", default: repo)
          end
        end
        [org, repo]
      end

      def prompt(label, default: nil)
        return default if @opts[:force]

        print("#{label}#{" [#{default}]" if default}: ")
        ans = $stdin.gets&.strip
        ans = nil if ans == ""
        ans || default || abort!("#{label} is required")
      end

      def ensure_remote_alignment!(git, name, url)
        # Validate URL presence to avoid passing nil to Open3
        abort!("Internal error: URL for remote '#{name}' is empty") if url.nil? || url.to_s.strip.empty?
        # We need remote management capabilities via capture to avoid adding adapter methods right now.
        # Fails if GitAdapter is not present as required.
        existing = git.remotes
        if existing.include?(name)
          current = git.remote_url(name)
          if current != url
            sh_git!(git, ["remote", "set-url", name, url])
          end
        else
          # Check if any remote already points to this URL under a different name; rename it
          urls = git.remotes_with_urls
          if (pair = urls.find { |_n, u| u == url })
            old = pair[0]
            sh_git!(git, ["remote", "rename", old, name]) unless old == name
          else
            sh_git!(git, ["remote", "add", name, url])
          end
        end
      end

      def configure_all_remote!(git, names, urls)
        all = names[:all]
        # Remove existing 'all' to recreate cleanly
        if git.remotes.include?(all)
          sh_git!(git, ["remote", "remove", all])
        end
        # Create with origin fetch URL; we will add multiple pushurls
        origin_url = urls[@opts[:origin].to_sym]
        sh_git!(git, ["remote", "add", all, origin_url])
        # Ensure fetch only from origin (set fetch refspec to match origin's default)
        # We'll reset fetch to +refs/heads/*:refs/remotes/all/* from origin remote
        # Simpler: disable fetch by clearing fetch then add one matching origin
        sh_git!(git, ["config", "--unset-all", "remote.#{all}.fetch"]) # ignore failure
        # Emulate origin default fetch
        sh_git!(git, ["config", "--add", "remote.#{all}.fetch", "+refs/heads/*:refs/remotes/#{all}/*"])
        # Configure push to all forges
        %i[github gitlab codeberg].each do |forge|
          sh_git!(git, ["config", "--add", "remote.#{all}.pushurl", forge_urls_entry(forge, urls)])
        end
      end

      def forge_urls_entry(forge, urls)
        urls[forge]
      end

      def sh_git!(git, args)
        # Ensure no nil sneaks into the argv to Open3 (TypeError avoidance)
        if args.any? { |a| a.nil? || (a.respond_to?(:strip) && a.strip.empty?) }
          abort!("Internal error: Attempted to run 'git #{args.inspect}' with an empty argument")
        end
        out, ok = git.capture(args)
        unless ok
          abort!("git #{args.join(" ")} failed: #{out}")
        end
        out
      end

      def show_remotes!(git)
        out, ok = git.capture(["remote", "-v"])
        if ok && !out.to_s.strip.empty?
          say("\nCurrent remotes (git remote -v):")
          puts out
        else
          # Fallback: print the fetch URLs mapping
          say("\nCurrent remotes (name => fetch URL):")
          git.remotes_with_urls.each do |name, url|
            puts "  #{name}\t#{url} (fetch)"
          end
        end
      end

      # Try fetching from each configured forge remote. Returns a hash of forge=>boolean
      def attempt_fetches!(git, names)
        results = {}
        {
          github: names[:github],
          gitlab: names[:gitlab],
          codeberg: names[:codeberg]
        }.each do |forge, remote_name|
          next unless remote_name

          ok = git.fetch(remote_name)
          results[forge] = !!ok
          say("Fetched from #{forge} (remote: #{remote_name}) => #{ok ? "OK" : "FAILED"}")
        end
        results
      end

      # Write per-forge availability to .kettle/forges.yml for kettle-jem,
      # which renders it into the README forge badges and Federated DVCS
      # table. Manually opted-out ("off") forges survive re-runs.
      def write_forge_state!(results)
        states = FORGES.to_h { |forge| [forge.to_s, results[forge] ? "live" : "pending"] }
        preserve_off_states!(states)
        FileUtils.mkdir_p(File.dirname(FORGES_STATE_PATH))
        File.write(FORGES_STATE_PATH, <<~YAML)
          # Written by kettle-dvcs; consumed by kettle-jem README templating.
          # states: live (verified reachable), pending (not yet), off (opted out manually).
          # Values are quoted: bare `off`/`on` parse as booleans in YAML 1.1.
          origin: #{@opts[:origin]}
          forges:
            github: "#{states.fetch("github")}"
            gitlab: "#{states.fetch("gitlab")}"
            codeberg: "#{states.fetch("codeberg")}"
        YAML
        summary = FORGES.map { |forge| "#{forge}=#{states.fetch(forge.to_s)}" }.join(", ")
        say("Wrote #{FORGES_STATE_PATH} (#{summary})")
      end

      def preserve_off_states!(states)
        return unless File.file?(FORGES_STATE_PATH)

        existing = YAML.safe_load_file(FORGES_STATE_PATH, permitted_classes: [], aliases: false)
        return unless existing.is_a?(Hash) && existing["forges"].is_a?(Hash)

        existing["forges"].each do |name, value|
          state = value.is_a?(Hash) ? value["state"] : value
          state = "off" if state == false # YAML 1.1 parses bare `off` as false
          states[name.to_s] = "off" if state.to_s == "off" && states.key?(name.to_s)
        end
      rescue Psych::Exception
        nil
      end

      # Print import links for any forge that is still unavailable.
      def print_import_links(results)
        return if FORGES.all? { |forge| results[forge] }

        say("\nSome forges are not yet available. Use these import links to create mirrors:")
        FORGES.each do |forge|
          next if results[forge]

          say("  - #{forge.capitalize} import: #{FORGE_MIGRATION_TOOLS[forge]}")
        end
      end

      # --create: attempt to create mirrors for forges that failed fetch, then
      # re-fetch to verify. GitLab supports push-to-create; Codeberg disables
      # it, so creation goes through the Forgejo API (CB_TOKEN required).
      def create_missing_mirrors!(git, names, org, repo, results)
        branch = detect_default_branch!(git)
        FORGES.each do |forge|
          next if results[forge]

          remote = names[forge]
          next unless remote

          created = case forge
          when :gitlab then create_gitlab_mirror!(git, remote, org, repo, branch)
          when :codeberg then create_codeberg_mirror!(git, remote, org, repo, branch)
          else
            say("  - #{forge}: cannot auto-create; use #{FORGE_MIGRATION_TOOLS[forge]}")
            false
          end
          next unless created

          verified = git.fetch(remote)
          results[forge] = !!verified
          say("  - #{forge}: mirror created and verified") if results[forge]
          say("  - #{forge}: created, but verification fetch still fails") unless results[forge]
        end
        results
      end

      # GitLab creates a project when pushing to a nonexistent path in a
      # namespace you can create in (push-to-create). New projects are
      # PRIVATE, so visibility is flipped to public via API when a token is
      # available; otherwise the settings link is printed. Beware: pushing to
      # a previously renamed path silently targets the renamed project
      # instead of creating a new one, so the output is checked for the
      # "was created" notice.
      def create_gitlab_mirror!(git, remote, org, repo, branch)
        say("  - gitlab: attempting push-to-create (git push #{remote} #{branch})...")
        out, ok = git.capture(["push", remote, branch])
        unless ok
          say("  - gitlab: push-to-create failed: #{out}")
          return false
        end
        if out.to_s.match?(/redirect/i)
          say("  - gitlab: push followed a rename redirect; refusing to treat that as mirror creation")
          return false
        end
        if out.to_s.include?("was created")
          token = ENV["GL_TOKEN"] || ENV["GITLAB_TOKEN"]
          if token.to_s.empty?
            say("  - gitlab: project created as PRIVATE. Make it public: https://gitlab.com/#{org}/#{repo}/-/edit (or set GL_TOKEN)")
          else
            make_gitlab_project_public!(org, repo, token)
          end
        else
          say("  - gitlab: pushed to existing project (fetch failure may be auth/visibility related)")
        end
        true
      end

      def make_gitlab_project_public!(org, repo, token)
        path = URI.encode_www_form_component("#{org}/#{repo}")
        code, = http_json_request(:put, "https://gitlab.com/api/v4/projects/#{path}", headers: {"PRIVATE-TOKEN" => token}, payload: {visibility: "public"})
        if (200..299).cover?(code)
          say("  - gitlab: project visibility set to public")
        else
          say("  - gitlab: could not set visibility via API (#{code}); make it public: https://gitlab.com/#{org}/#{repo}/-/edit")
        end
      end

      # Codeberg (Forgejo) disables push-to-create, so the repository is
      # created via API (personal namespace vs org chosen from the token's
      # user), then content is mirrored with a normal push.
      def create_codeberg_mirror!(git, remote, org, repo, branch)
        token = ENV["CB_TOKEN"] || ENV["CODEBERG_TOKEN"]
        if token.to_s.empty?
          say("  - codeberg: push-to-create is disabled on Codeberg; set CB_TOKEN to create via API, or use #{FORGE_MIGRATION_TOOLS[:codeberg]}")
          return false
        end
        code, user = http_json_request(:get, "https://codeberg.org/api/v1/user", headers: {"Authorization" => "token #{token}"})
        unless (200..299).cover?(code)
          say("  - codeberg: API authentication failed (#{code}); check CB_TOKEN")
          return false
        end
        endpoint = if user["login"].to_s.casecmp(org).zero?
          "https://codeberg.org/api/v1/user/repos"
        else
          "https://codeberg.org/api/v1/orgs/#{URI.encode_www_form_component(org)}/repos"
        end
        code, body = http_json_request(:post, endpoint, headers: {"Authorization" => "token #{token}"}, payload: {name: repo, private: false})
        unless [201, 409].include?(code) # 409: repo already exists
          say("  - codeberg: repo creation failed (#{code}): #{body["message"]}")
          return false
        end
        out, ok = git.capture(["push", remote, branch])
        say("  - codeberg: push failed: #{out}") unless ok
        ok
      end

      def http_json_request(method, url, headers:, payload: nil)
        uri = URI(url)
        request = case method
        when :get then Net::HTTP::Get.new(uri)
        when :post then Net::HTTP::Post.new(uri)
        when :put then Net::HTTP::Put.new(uri)
        else
          raise ArgumentError, "unsupported HTTP method: #{method}"
        end
        headers.each { |key, value| request[key] = value }
        request["Accept"] = "application/json"
        if payload
          request["Content-Type"] = "application/json"
          request.body = JSON.generate(payload)
        end
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") { |http| http.request(request) }
        body = begin
          JSON.parse(response.body.to_s)
        rescue JSON::ParserError
          {}
        end
        [response.code.to_i, body]
      rescue => e
        say("  - HTTP #{method.to_s.upcase} #{url} failed: #{e.class}: #{e.message}")
        [0, {}]
      end

      def say(msg)
        puts msg
      end

      def abort!(msg)
        warn(msg)
        Kettle::Dev::ExitAdapter.exit(1)
      end
    end
  end
end
