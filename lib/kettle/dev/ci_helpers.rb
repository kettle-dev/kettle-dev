# frozen_string_literal: true

# External stdlib
require "open3"
require "net/http"
require "json"
require "uri"
require "fileutils"

module Kettle
  module Dev
    # GitHub API rejected the request because the token is invalid/revoked.
    class CIAuthError < StandardError; end

    # Non-retryable CI setup/configuration failure (wrong remote / 404,
    # unpushed commit, Actions disabled, broken workflow YAML, trigger mismatch,
    # or redirect loop) that must fail fast rather than waiting for timeout.
    class CIConfigurationError < StandardError; end

    # GitHub API quota exhausted. Recoverable: retry after the reset time.
    class CIRateLimitError < StandardError
      attr_reader :reset_at

      def initialize(message, reset_at: nil)
        @reset_at = reset_at
        super(message)
      end
    end

    # CI-related helper functions used by Rake tasks and release tooling.
    #
    # This module only exposes module-functions (no instance state) and is
    # intentionally small so it can be required by both Rake tasks and the
    # kettle-release executable.
    module CIHelpers
      module_function

      # Determine the project root directory.
      # @return [String] absolute path to the project root
      def project_root
        # Too difficult to test every possible branch here, so ignoring
        # simplecov:disable
        dir = if defined?(Rake) && Rake&.application&.respond_to?(:original_dir)
          Rake.application.original_dir
        end
        # simplecov:enable
        dir || Dir.pwd
      end

      # Return the repository root used by release CI monitoring. Monorepo
      # member releases execute from a subdirectory but monitor workflows
      # stored at the shared repository root.
      # @return [String] absolute CI project root
      def ci_project_root
        ENV.fetch("K_RELEASE_CI_ROOT", project_root)
      end

      # Parse the GitHub owner/repo from the configured origin remote.
      # Supports SSH and HTTPS remote URL forms.
      # @return [Array(String, String), nil] [owner, repo] or nil when unavailable
      def repo_info
        out, status = Open3.capture2("git", "config", "--get", "remote.origin.url")
        return unless status.success?

        parse_hosted_repo(out.strip, "github.com")
      end

      # Current git branch name, or nil when not in a repository.
      # @return [String, nil]
      def current_branch
        out, status = Open3.capture2("git", "rev-parse", "--abbrev-ref", "HEAD")
        status.success? ? out.strip : nil
      end

      # Current git commit SHA, or nil when unavailable.
      # @return [String, nil]
      def current_head_sha
        out, status = Open3.capture2("git", "rev-parse", "HEAD")
        status.success? ? out.strip : nil
      end

      # List workflow YAML basenames under .github/workflows at the given root.
      # Excludes maintenance workflows defined by {#exclusions}, slow workflows
      # matched by {#slow_workflow?}, and non-gating workflows (all jobs
      # soft-fail / experimental / continue-on-error) matched by
      # {#non_gating_workflow?}.
      # @param root [String] project root (defaults to {#project_root})
      # @return [Array<String>] sorted list of basenames (e.g., "ci.yml")
      def workflows_list(root = project_root)
        workflows_dir = File.join(root, ".github", "workflows")
        files = if Dir.exist?(workflows_dir)
          Dir[File.join(workflows_dir, "*.yml")] + Dir[File.join(workflows_dir, "*.yaml")]
        else
          []
        end
        files.each_with_object([]) do |path, list|
          name = File.basename(path)
          next if exclusions.include?(name) || slow_workflow?(name) || non_gating_workflow?(path)

          list << name
        end.uniq.sort
      end

      # Workflows that are slow or resource constrained (macOS runner pool, Windows,
      # non-Linux platform matrices, dependency/engine "heads") and must never gate or delay a release.
      # Matched on basename rather than a fixed list because templates vary the exact names.
      SLOW_WORKFLOW_PATTERN = /mac|windows|heads|platforms/i

      # Action reference pattern for soft-fail wrappers that never fail a workflow conclusion.
      SOFT_FAIL_ACTION_PATTERN = %r{/soft-fail(?:@|\z)}i

      # Strict allow-list of workflow basenames that execute the project's test suite.
      # Used by CIMonitor's optional CI time limit to verify tests passed before allowing
      # still-running or queued secondary workflows to be bypassed.
      TEST_WORKFLOW_PATTERN = /\A(current|locked_deps|unlocked_deps|supported|unsupported|rspec|spec|test|tests|ci)\.ya?ml\z/i

      # @param name [String] workflow basename
      # @return [Boolean]
      def slow_workflow?(name)
        name.to_s.match?(SLOW_WORKFLOW_PATTERN)
      end

      # Returns true when every job in the local workflow YAML is non-gating
      # (job-level `continue-on-error: true`, an experimental/head matrix whose
      # entries all satisfy `continue-on-error`, or a `soft-fail` step wrapper).
      # Malformed YAML returns false so {#validate_workflow_yaml!} still reports it.
      # @param path [String] path to workflow YAML file
      # @return [Boolean]
      def non_gating_workflow?(path)
        return false unless File.file?(path)

        doc = Kettle::Dev.safe_load_yaml(File.read(path), aliases: true)
        return false unless doc.is_a?(Hash)

        jobs = doc["jobs"]
        return false unless jobs.is_a?(Hash) && !jobs.empty?

        jobs.each_value.all? { |job| non_gating_job?(job) }
      rescue
        false
      end

      # @param job [Object] parsed workflow job mapping
      # @return [Boolean]
      def non_gating_job?(job)
        return false unless job.is_a?(Hash)

        coe = job["continue-on-error"]
        return true if coe == true

        includes = job.dig("strategy", "matrix", "include")
        if includes.is_a?(Array) && !includes.empty? && coe.is_a?(String)
          return true if coe.include?("matrix.experimental") && includes.all? { |entry| entry.is_a?(Hash) && entry["experimental"] == true }
          return true if coe.include?("endsWith(matrix.ruby, 'head')") && includes.all? { |entry| entry.is_a?(Hash) && entry["ruby"].to_s.end_with?("head") }
        end

        steps = job["steps"]
        return false unless steps.is_a?(Array) && !steps.empty?

        steps.any? { |step| step.is_a?(Hash) && step["uses"].to_s.match?(SOFT_FAIL_ACTION_PATTERN) }
      end

      # @param name [String] workflow basename
      # @return [Boolean]
      def test_workflow?(name)
        name.to_s.match?(TEST_WORKFLOW_PATTERN)
      end

      # List of workflow files to exclude from interactive menus and checks.
      # @return [Array<String>]
      def exclusions
        %w[
          auto-assign.yml
          codeql-analysis.yml
          danger.yml
          dependency-review.yml
          discord-notifier.yml
          opencollective.yml
          perf-comment.yml
          scorecard-analysis.yml
        ]
      end

      # Fetch latest workflow run info for a given workflow and branch via GitHub API.
      # @param owner [String]
      # @param repo [String]
      # @param workflow_file [String] the workflow basename (e.g., "ci.yml")
      # @param branch [String, nil] branch to query; defaults to {#current_branch}
      # @param token [String, nil] OAuth token for higher rate limits; defaults to {#default_token}
      # @return [Hash{String=>String,Integer}, nil] minimal run info or nil on error/none
      def latest_run(owner:, repo:, workflow_file:, branch: nil, token: default_token, require_head: false, head_sha: nil)
        return unless owner && repo

        b = branch || current_branch
        return unless b

        # Scope to the exact commit SHA when available to avoid picking up a previous run on the same branch.
        sha = head_sha || current_head_sha
        data = github_get_json(
          "https://api.github.com/repos/#{owner}/#{repo}/actions/workflows/#{workflow_file}/runs?branch=#{URI.encode_www_form_component(b)}&per_page=100",
          token: token
        )
        return unless data

        runs = Array(data["workflow_runs"]) || []
        # Match by head_sha first. There may be multiple builds for one commit;
        # always select the most recent build rather than trusting API order.
        run = if sha
          match = preferred_head_run(runs.select { |r| r["head_sha"] == sha })
          match ||= latest_repository_workflow_run(owner: owner, repo: repo, workflow_file: workflow_file, branch: b, head_sha: sha, token: token)
          require_head ? match : (match || runs.first)
        else
          runs.first unless require_head
        end
        return unless run

        {
          "status" => run["status"],
          "conclusion" => run["conclusion"],
          "html_url" => run["html_url"],
          "id" => run["id"],
          "head_sha" => run["head_sha"]
        }
      rescue Kettle::Dev::CIAuthError, Kettle::Dev::CIRateLimitError, Kettle::Dev::CIConfigurationError
        # Auth and configuration failures are fatal; rate limits are recoverable
        # but must reach the monitor (which parks until the reset) — swallowing
        # any of them turns the poll into an infinite 0/N tick.
        raise
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        nil
      end

      # Fetch all workflow runs for +head_sha+ in a single API request and return
      # a Hash of workflow basename => latest normalized run hash. Returns nil on
      # transient failure or when total_count exceeds 100 so callers can fall back
      # to per-workflow {#latest_run} queries.
      # @param owner [String]
      # @param repo [String]
      # @param head_sha [String]
      # @param token [String, nil]
      # @return [Hash{String => Hash}, nil]
      def latest_runs_for_head(owner:, repo:, head_sha:, token: default_token)
        return nil if owner.to_s.empty? || repo.to_s.empty? || head_sha.to_s.empty?

        url = "https://api.github.com/repos/#{owner}/#{repo}/actions/runs?head_sha=#{URI.encode_www_form_component(head_sha)}&per_page=100"
        data = github_get_json(url, token: token)
        return nil unless data.is_a?(Hash)
        return nil if data["total_count"].to_i > 100

        grouped = Hash.new { |h, k| h[k] = [] }
        Array(data["workflow_runs"]).each do |run|
          wf = File.basename(run["path"].to_s)
          next if wf.empty?

          grouped[wf] << run
        end

        grouped.each_with_object({}) do |(wf, runs), memo|
          run = preferred_head_run(runs)
          next unless run

          memo[wf] = {
            "status" => run["status"],
            "conclusion" => run["conclusion"],
            "html_url" => run["html_url"],
            "id" => run["id"],
            "head_sha" => run["head_sha"]
          }
        end
      rescue Kettle::Dev::CIAuthError, Kettle::Dev::CIRateLimitError, Kettle::Dev::CIConfigurationError
        raise
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        nil
      end

      def latest_repository_workflow_run(owner:, repo:, workflow_file:, branch:, head_sha:, token:)
        data = github_get_json(
          "https://api.github.com/repos/#{owner}/#{repo}/actions/runs?branch=#{URI.encode_www_form_component(branch)}&per_page=100",
          token: token
        )
        return unless data

        workflow_path = ".github/workflows/#{workflow_file}"
        preferred_head_run(
          Array(data["workflow_runs"]).select do |run|
            run["head_sha"] == head_sha && run["path"] == workflow_path
          end
        )
      end

      # GitHub can return multiple builds for the same commit, including an
      # older failed run before a later retry. Select by run recency so an old
      # conclusion cannot mask the newest build. `updated_at` also matters for
      # reruns, which retain the original run's creation timestamp.
      def preferred_head_run(runs)
        runs.max_by do |run|
          created_at = run["created_at"].to_s
          updated_at = run["updated_at"].to_s
          effective_at = [created_at, updated_at].max
          [effective_at, run["run_number"].to_i, run["run_attempt"].to_i, run["id"].to_i]
        end
      end

      # Rate-limit budget shared by every CIHelpers caller. The budget is
      # enforced MACHINE-WIDE: parallel family releases (kettle-family spawns
      # one kettle-release process per member job, and every family can run
      # concurrently) all share one GitHub per-token quota, so the limiter
      # coordinates through an flock'd ledger file under XDG state rather than
      # per-process memory. kettle-dev owns the file because it makes the
      # requests; kettle-family never calls the API itself.
      CI_RATE_BUDGET_PER_MINUTE = (ENV["K_RELEASE_CI_REQUESTS_PER_MINUTE"] || 90).to_f
      CI_RATE_MIN_INTERVAL = CI_RATE_BUDGET_PER_MINUTE.positive? ? 60.0 / CI_RATE_BUDGET_PER_MINUTE : 0.0
      @ci_rate_lock = Mutex.new

      # Ledger location: XDG_STATE_HOME/kettle-dev/ci-rate-budget.json
      # (XDG default is ~/.local/state). Overridable wholesale with
      # K_RELEASE_CI_RATE_STATE_FILE. Read at CALL time (not frozen at load)
      # so test suites can point the limiter at a per-run tmp ledger via
      # stubbed_env: the shared ledger is effectively a local production
      # system and specs must never consume or corrupt its state.
      def ci_rate_state_path
        override = ENV["K_RELEASE_CI_RATE_STATE_FILE"]
        return override if override && !override.empty?

        base = ENV["XDG_STATE_HOME"]
        base = (base && !base.empty?) ? base : File.join(Dir.home, ".local", "state")
        File.join(base, "kettle-dev", "ci-rate-budget.json")
      end

      # Cross-process spacing, ticket-style: each caller claims the next
      # request slot under an exclusive flock on the ledger file, RELEASES the
      # lock, and only then sleeps out its wait. The critical section is a few
      # microseconds regardless of budget, so hammering claimers queue briefly
      # on the flock instead of each holding it for a whole interval — the old
      # in-lock sleep serialized the whole machine behind one interval per
      # claim, and a claimer wedged mid-sleep deadlocked every other process
      # (observed in CI: a spec-run worker held the flock for minutes while
      # its peers silently starved past the watchdog threshold).
      # The flock is released automatically if a process dies. A missing or
      # corrupt ledger starts fresh.
      def github_rate_limit_wait!
        return if CI_RATE_MIN_INTERVAL.zero?

        wait = claim_ci_rate_slot
        sleep(wait) if wait.positive?
      end

      # Un-mocked wall-clock seconds for cross-process rate-limit coordination.
      # Must not use Time.now: Timecop in test suites shifts Time.now relative
      # to background threads and other OS processes, turning slot - now into
      # multi-minute real sleep() calls when CI runs near midnight UTC.
      def ci_rate_now
        Process.clock_gettime(Process::CLOCK_REALTIME)
      end

      # Returns how long the caller must wait before its request (0.0 when the
      # budget is unspent). Never sleeps itself. Lock hold time is bounded by
      # the file IO only.
      def claim_ci_rate_slot
        ci_rate_claim_with_slot.first
      end

      # The claim workhorse: returns [wait, slot] — the wait the caller must
      # observe and the absolute slot reserved in the ledger — both captured
      # INSIDE the flock, so callers (specs) can assert on exact reservations
      # without a post-claim clock read that scheduler stalls skew.
      def ci_rate_claim_with_slot
        @ci_rate_lock.synchronize do
          path = ci_rate_state_path
          dir = File.dirname(path)
          begin
            FileUtils.mkdir_p(dir)
          rescue SystemCallError
            # No writable state dir: degrade to in-process throttling only.
            return ci_rate_claim_in_process_with_slot
          end

          begin
            File.open(path, File::RDWR | File::CREAT, 0o644) do |f|
              f.flock(File::LOCK_EX)
              payload = f.size.zero? ? {} : JSON.parse(f.read)
              last = payload["next_slot"] || payload["last_request"] || 0.0
              now = ci_rate_now
              # Absurdly future (clock skew) or ancient entries start fresh.
              last = 0.0 if !last.is_a?(Numeric) || (last - now).abs > 3600
              slot = [last + CI_RATE_MIN_INTERVAL, now].max
              f.rewind
              f.truncate(0)
              f.write(JSON.generate({"next_slot" => slot}))
              f.flush
              wait = slot - now
              return [wait.positive? ? wait : 0.0, slot]
            end
          rescue SystemCallError, JSON::ParserError
            # Ledger unusable (read-only FS, broken JSON, no flock support):
            # degrade to in-process throttling rather than failing releases.
            return ci_rate_claim_in_process_with_slot
          end
        end
      end
      private_class_method :ci_rate_claim_with_slot

      # Fallback when no shared ledger is available. In-process ticket claims,
      # sized to the same budget; the caller sleeps outside this method.
      def ci_rate_claim_in_process
        ci_rate_claim_in_process_with_slot.first
      end

      # [wait, slot] pair for the in-process fallback, mirroring
      # ci_rate_claim_with_slot.
      # rubocop:disable ThreadSafety/ClassInstanceVariable -- callers hold @ci_rate_lock, so this state has no concurrent writers; the degradation path is intentionally module-scoped.
      def ci_rate_claim_in_process_with_slot
        @ci_rate_inproc_last = 0.0 unless defined?(@ci_rate_inproc_last)
        now = ci_rate_now
        slot = [@ci_rate_inproc_last + CI_RATE_MIN_INTERVAL, now].max
        @ci_rate_inproc_last = slot
        wait = slot - now
        [wait.positive? ? wait : 0.0, slot]
      end
      # rubocop:enable ThreadSafety/ClassInstanceVariable
      private_class_method :ci_rate_claim_in_process_with_slot

      MAX_GITHUB_REDIRECTS = 5
      PERMANENT_REDIRECT_CODES = [301, 308].freeze

      def github_request(url, token:, on_redirect: nil, max_redirects: MAX_GITHUB_REDIRECTS)
        current_url = url.to_s
        initial_host = URI(current_url).hostname
        redirects = []

        (max_redirects + 1).times do
          github_rate_limit_wait!
          uri = URI(current_url)
          req = Net::HTTP::Get.new(uri)
          req["User-Agent"] = "kettle-dev/ci-helpers"
          if token && !token.empty? && uri.hostname == initial_host
            req["Authorization"] = "token #{token}"
          end
          res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }

          # Dispatch on is_a? rather than `case`/===: verifying doubles
          # (instance_double(Net::HTTPOK)) used in specs do not reliably match
          # `Net::HTTPSuccess === res`, which silently degraded every stubbed
          # response to "no data".
          return [res, redirects] if res.is_a?(Net::HTTPSuccess)

          if res.is_a?(Net::HTTPRedirection)
            location = res["location"] || res["Location"]
            return [res, redirects] if location.nil? || location.empty?

            next_url = URI.join(current_url, location).to_s
            hop = {from: current_url, to: next_url, code: res.code.to_i}
            redirects << hop
            on_redirect&.call(hop)
            current_url = next_url
            next
          end

          return [res, redirects]
        end

        raise(
          Kettle::Dev::CIConfigurationError,
          "GitHub API exceeded #{max_redirects} redirects starting from #{url}."
        )
      end

      def github_get_json(url, token:, on_redirect: nil, **options)
        res, redirects = github_request(url, token: token, on_redirect: on_redirect)
        if on_redirect.nil?
          permanent = redirects.find { |hop| PERMANENT_REDIRECT_CODES.include?(hop[:code]) }
          if permanent
            warn(
              "[kettle-dev] WARNING: GitHub API permanently redirected #{permanent[:from]} -> " \
                "#{redirects.last[:to]} (HTTP #{permanent[:code]}). Update your git remote URL to the canonical repository."
            )
          end
        end

        if res.is_a?(Net::HTTPSuccess)
          JSON.parse(res.body)
        elsif res.is_a?(Net::HTTPUnauthorized)
          # 401 is not retryable: an invalid or revoked token fails EVERY
          # request, so a monitor treating it as "no data yet" would tick
          # forever at 0/N. Abort with an actionable message.
          raise(
            Kettle::Dev::CIAuthError,
            "GitHub API rejected the request (401: invalid or revoked token) for #{url}. " \
              "Check GITHUB_TOKEN / GH_TOKEN."
          )
        elsif res.is_a?(Net::HTTPForbidden)
          if res["X-RateLimit-Remaining"].to_i.zero?
            # Rate limited: recoverable. Honor the reset time, then let the
            # caller retry the poll cycle.
            reset_at = Time.at(res["X-RateLimit-Reset"].to_i).utc
            raise Kettle::Dev::CIRateLimitError.new(
              "GitHub API rate limit exceeded; resets at #{reset_at.strftime("%H:%M:%SZ")}",
              reset_at: reset_at
            )
          end

          # Non-quota 403 (e.g. resource permissions): treat as no data, like
          # other transient responses.
          nil
        else
          nil
        end
      end

      # Fetch GitHub repository metadata, following redirects and detecting 404.
      # Returns nil on transient/network errors so callers can fail open when offline.
      # @param owner [String]
      # @param repo [String]
      # @param token [String, nil]
      # @return [Hash, nil]
      def github_repo_info(owner:, repo:, token: default_token, **options)
        return unless owner && repo

        url = "https://api.github.com/repos/#{owner}/#{repo}"
        res, redirects = github_request(url, token: token)
        if res.is_a?(Net::HTTPSuccess)
          data = JSON.parse(res.body)
          {
            "data" => data,
            "full_name" => data["full_name"],
            "default_branch" => data["default_branch"],
            "archived" => data["archived"],
            "redirected" => redirects.any? { |hop| PERMANENT_REDIRECT_CODES.include?(hop[:code]) },
            "redirects" => redirects
          }
        elsif res.is_a?(Net::HTTPNotFound)
          raise(
            Kettle::Dev::CIConfigurationError,
            "GitHub repository #{owner}/#{repo} not found (HTTP 404). " \
              "Check the git remote URL and ensure GITHUB_TOKEN / GH_TOKEN has access to this repository."
          )
        elsif res.is_a?(Net::HTTPUnauthorized)
          raise(
            Kettle::Dev::CIAuthError,
            "GitHub API rejected the request (401: invalid or revoked token) for #{url}. " \
              "Check GITHUB_TOKEN / GH_TOKEN."
          )
        elsif res.is_a?(Net::HTTPForbidden) && res["X-RateLimit-Remaining"].to_i.zero?
          reset_at = Time.at(res["X-RateLimit-Reset"].to_i).utc
          raise Kettle::Dev::CIRateLimitError.new(
            "GitHub API rate limit exceeded; resets at #{reset_at.strftime("%H:%M:%SZ")}",
            reset_at: reset_at
          )
        end
      rescue Kettle::Dev::CIAuthError, Kettle::Dev::CIRateLimitError, Kettle::Dev::CIConfigurationError
        raise
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        nil
      end

      # Check whether a commit SHA exists on GitHub for the given repository.
      # Returns true when present, false on 404/422 (missing commit), or nil on unknown/network error.
      # @param owner [String]
      # @param repo [String]
      # @param head_sha [String]
      # @param token [String, nil]
      # @return [Boolean, nil]
      def github_commit_exists?(owner:, repo:, head_sha:, token: default_token, **options)
        return nil unless owner && repo && head_sha && !head_sha.empty?

        url = "https://api.github.com/repos/#{owner}/#{repo}/commits/#{URI.encode_www_form_component(head_sha)}"
        res, _redirects = github_request(url, token: token)
        return true if res.is_a?(Net::HTTPSuccess)
        return false if res.is_a?(Net::HTTPNotFound) || res.is_a?(Net::HTTPUnprocessableEntity)

        if res.is_a?(Net::HTTPUnauthorized)
          raise(
            Kettle::Dev::CIAuthError,
            "GitHub API rejected the request (401: invalid or revoked token) for #{url}. " \
              "Check GITHUB_TOKEN / GH_TOKEN."
          )
        elsif res.is_a?(Net::HTTPForbidden) && res["X-RateLimit-Remaining"].to_i.zero?
          reset_at = Time.at(res["X-RateLimit-Reset"].to_i).utc
          raise Kettle::Dev::CIRateLimitError.new(
            "GitHub API rate limit exceeded; resets at #{reset_at.strftime("%H:%M:%SZ")}",
            reset_at: reset_at
          )
        end
        nil
      rescue Kettle::Dev::CIAuthError, Kettle::Dev::CIRateLimitError, Kettle::Dev::CIConfigurationError
        raise
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        nil
      end

      # Fetch GitHub Actions repository permissions (e.g. {"enabled" => true/false}).
      # Returns nil when unavailable (e.g., 403/404 or network error).
      # @param owner [String]
      # @param repo [String]
      # @param token [String, nil]
      # @return [Hash, nil]
      def github_actions_permissions(owner:, repo:, token: default_token, **options)
        return nil unless owner && repo

        github_get_json(
          "https://api.github.com/repos/#{owner}/#{repo}/actions/permissions",
          token: token
        )
      rescue Kettle::Dev::CIAuthError, Kettle::Dev::CIRateLimitError, Kettle::Dev::CIConfigurationError
        raise
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        nil
      end

      # Fetch GitHub Actions workflow definitions registered on GitHub.
      # Returns nil when unavailable.
      # @param owner [String]
      # @param repo [String]
      # @param token [String, nil]
      # @return [Array<Hash>, nil]
      def github_actions_workflows(owner:, repo:, token: default_token, **options)
        return nil unless owner && repo

        data = github_get_json(
          "https://api.github.com/repos/#{owner}/#{repo}/actions/workflows?per_page=100",
          token: token
        )
        return nil unless data.is_a?(Hash) && data.key?("workflows")

        Array(data["workflows"])
      rescue Kettle::Dev::CIAuthError, Kettle::Dev::CIRateLimitError, Kettle::Dev::CIConfigurationError
        raise
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        nil
      end

      # Rewrite a GitHub remote URL to point at a new owner/repo while preserving
      # SSH vs HTTPS scheme and optional .git suffix.
      # @param url [String]
      # @param new_owner [String]
      # @param new_repo [String]
      # @return [String]
      def rewrite_github_remote_url(url, new_owner, new_repo)
        raw = url.to_s.strip
        suffix = raw.end_with?(".git") ? ".git" : ""
        if raw.start_with?("git@github.com:")
          "git@github.com:#{new_owner}/#{new_repo}#{suffix}"
        elsif raw =~ %r{\A((?:git\+)?ssh://[^/]+/)}
          "#{Regexp.last_match(1)}#{new_owner}/#{new_repo}#{suffix}"
        else
          "https://github.com/#{new_owner}/#{new_repo}#{suffix}"
        end
      end

      # Parse monitored local workflow YAML files and fail fast on syntax or structure errors.
      # @param root [String]
      # @param workflows [Array<String>]
      # @return [Hash{String => Hash}] parsed workflow documents keyed by filename
      def validate_workflow_yaml!(root:, workflows:, **options)
        documents = {}
        Array(workflows).each do |wf|
          path = File.join(root.to_s, ".github", "workflows", wf)
          next unless File.file?(path)

          begin
            doc = Kettle::Dev.safe_load_yaml(File.read(path), aliases: true)
          rescue Psych::Exception => error
            raise(
              Kettle::Dev::CIConfigurationError,
              "Workflow YAML syntax error in .github/workflows/#{wf}: #{error.message}. " \
                "Fix the workflow file before releasing."
            )
          end

          unless doc.is_a?(Hash)
            raise(
              Kettle::Dev::CIConfigurationError,
              "Workflow .github/workflows/#{wf} is not a valid YAML mapping. " \
                "Fix the workflow file before releasing."
            )
          end

          documents[wf] = doc
        end
        documents
      end

      # Validate that each parsed workflow document can actually trigger on the
      # target branch. Raises CIConfigurationError when one or more workflows
      # have incompatible triggers.
      # @param documents [Hash{String => Hash}]
      # @param branch [String]
      # @param default_branch [String, nil]
      # @return [void]
      def validate_workflow_triggers!(documents:, branch:, default_branch: nil, **options)
        mismatched = []
        documents.each do |wf, doc|
          next if workflow_can_trigger_for_branch?(doc, branch: branch, default_branch: default_branch)

          triggers = workflow_triggers(doc)
          mismatched << "#{wf} (#{describe_workflow_triggers(triggers)})"
        end
        return if mismatched.empty?

        raise(
          Kettle::Dev::CIConfigurationError,
          "GitHub Actions workflow trigger mismatch for branch '#{branch}': #{mismatched.join(", ")}. " \
            "Update the workflow `on:` triggers for '#{branch}' or select runnable workflows with --ci-workflows."
        )
      end

      # Extract the `on:` trigger block from a parsed workflow document.
      # Psych (YAML 1.1) parses an unquoted `on:` key as boolean `true`.
      # @param document [Hash]
      # @return [Object]
      def workflow_triggers(document)
        return nil unless document.is_a?(Hash)

        document.key?("on") ? document["on"] : document[true]
      end

      # Whether a workflow document can trigger for the given branch.
      # On the default branch, ReleaseCLI pushes directly without opening a PR or
      # dispatching workflow_dispatch, so a matching `push` trigger is required.
      # On non-default branches (or when default_branch is unknown), `pull_request`
      # or `workflow_dispatch` may trigger CI as well.
      # @param document [Hash]
      # @param branch [String]
      # @param default_branch [String, nil]
      # @return [Boolean]
      def workflow_can_trigger_for_branch?(document, branch:, default_branch: nil, **options)
        triggers = workflow_triggers(document)
        return false if triggers.nil?
        return true if push_trigger_matches_branch?(triggers, branch)

        on_default_branch = !default_branch.nil? && !default_branch.empty? && branch == default_branch
        return false if on_default_branch

        trigger_present?(triggers, "pull_request") || trigger_present?(triggers, "workflow_dispatch")
      end

      # @param triggers [Object]
      # @param branch [String]
      # @return [Boolean]
      def push_trigger_matches_branch?(triggers, branch)
        case triggers
        when String, Symbol
          triggers.to_s == "push"
        when Array
          triggers.any? { |t| t.to_s == "push" }
        when Hash
          return false unless triggers.key?("push") || triggers.key?(:push)

          push_cfg = triggers.key?("push") ? triggers["push"] : triggers[:push]
          return true if push_cfg.nil?
          return true unless push_cfg.is_a?(Hash)

          branches = push_cfg["branches"]
          branches_ignore = push_cfg["branches-ignore"]
          tags = push_cfg["tags"]
          tags_ignore = push_cfg["tags-ignore"]

          return false if branches.nil? && branches_ignore.nil? && (!tags.nil? || !tags_ignore.nil?)
          return github_branch_patterns_match?(branch, Array(branches)) unless branches.nil?
          return !github_branch_patterns_match?(branch, Array(branches_ignore)) unless branches_ignore.nil?

          true
        else
          false
        end
      end

      # @param triggers [Object]
      # @param name [String]
      # @return [Boolean]
      def trigger_present?(triggers, name)
        case triggers
        when String, Symbol
          triggers.to_s == name
        when Array
          triggers.any? { |t| t.to_s == name }
        when Hash
          triggers.key?(name) || triggers.key?(name.to_sym)
        else
          false
        end
      end

      # Evaluate GitHub Actions branch glob patterns (including leading `!` negations).
      # @param branch [String]
      # @param patterns [Array<String>]
      # @return [Boolean]
      def github_branch_patterns_match?(branch, patterns)
        matched = false
        Array(patterns).each do |raw_pattern|
          pattern = raw_pattern.to_s
          if pattern.start_with?("!")
            negated = pattern.sub(/\A!/, "")
            matched = false if github_glob_to_regexp(negated).match?(branch)
          elsif github_glob_to_regexp(pattern).match?(branch)
            matched = true
          end
        end
        matched
      end

      # Convert a GitHub Actions glob pattern (`**`, `*`, `?`) into an anchored Regexp.
      # @param pattern [String]
      # @return [Regexp]
      def github_glob_to_regexp(pattern)
        escaped = pattern.to_s.gsub(/(\*\*|\*|\?|[^*?]+)/) do |token|
          case token
          when "**" then ".*"
          when "*" then "[^/]*"
          when "?" then "[^/]"
          else Regexp.escape(token)
          end
        end
        /\A#{escaped}\z/
      end

      # Human-readable summary of a workflow's configured `on:` triggers.
      # @param triggers [Object]
      # @return [String]
      def describe_workflow_triggers(triggers)
        case triggers
        when nil
          "missing `on:` triggers"
        when String, Symbol
          "triggers: #{triggers}"
        when Array
          "triggers: #{triggers.join(", ")}"
        when Hash
          parts = triggers.map do |key, value|
            if key.to_s == "push" && value.is_a?(Hash) && value["branches"]
              "push[branches: #{Array(value["branches"]).join(", ")}]"
            elsif key.to_s == "push" && value.is_a?(Hash) && value["branches-ignore"]
              "push[branches-ignore: #{Array(value["branches-ignore"]).join(", ")}]"
            else
              key.to_s
            end
          end
          "triggers: #{parts.join(", ")}"
        else
          "invalid `on:` triggers"
        end
      end

      # Whether a run has completed successfully.
      # @param run [Hash, nil]
      # @return [Boolean]
      def success?(run)
        run && run["status"] == "completed" && run["conclusion"] == "success"
      end

      # Whether a run has completed with a non-success conclusion.
      # @param run [Hash, nil]
      # @return [Boolean]
      def failed?(run)
        run && run["status"] == "completed" && run["conclusion"] && run["conclusion"] != "success"
      end

      # Jobs of a workflow run. Used to detect a failed job BEFORE the
      # workflow-level status completes: a large matrix keeps the run
      # in_progress for many minutes after its first job has already
      # concluded failure, while an operator watching the Actions UI sees
      # the red job immediately.
      # @param owner [String]
      # @param repo [String]
      # @param run_id [Integer, String]
      # @param token [String, nil]
      # @return [Array<Hash>] job summaries: name, status, conclusion, html_url
      def run_jobs(owner:, repo:, run_id:, token: default_token)
        return [] unless owner && repo && run_id

        data = github_get_json(
          "https://api.github.com/repos/#{owner}/#{repo}/actions/runs/#{run_id}/jobs?per_page=100",
          token: token
        )
        return [] unless data

        Array(data["jobs"]).map do |job|
          {
            "name" => job["name"],
            "status" => job["status"],
            "conclusion" => job["conclusion"],
            "html_url" => job["html_url"]
          }
        end
      rescue Kettle::Dev::CIAuthError, Kettle::Dev::CIRateLimitError, Kettle::Dev::CIConfigurationError
        # See latest_run: auth/configuration/rate-limit failures must abort or
        # park the monitor, not degrade to "no jobs yet".
        raise
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        []
      end

      # Matrix lanes (macOS, Windows) live inside ordinary workflows as jobs named
      # after matrix.os, so filename filtering can't skip them; filter by job name.
      SLOW_JOB_PATTERN = /macos|windows/i

      # @param name [String]
      # @return [Boolean]
      def slow_job?(name)
        name.to_s.match?(SLOW_JOB_PATTERN) || slow_workflow?(name)
      end

      # Judge a run from its jobs, ignoring slow (macOS/Windows/heads) jobs.
      # @param jobs [Array<Hash>, nil] result of {#run_jobs}
      # @param run_completed [Boolean] whether the run itself has completed
      # @return [Array(Symbol, Hash)] [:failed, job] | [:passed, nil] | [nil, nil] (undecided)
      def release_jobs_verdict(jobs, run_completed: false)
        relevant = Array(jobs).reject { |job| slow_job?(job["name"]) }
        return [nil, nil] if relevant.empty?

        bad = relevant.find do |job|
          job["status"] == "completed" && job["conclusion"] && !%w[success skipped].include?(job["conclusion"])
        end
        return [:failed, bad] if bad

        # The jobs endpoint is capped at 100 per page; a truncated list can't prove success early.
        truncated = Array(jobs).size >= 100 && !run_completed
        all_done = relevant.all? { |job| job["status"] == "completed" }
        (all_done && !truncated) ? [:passed, nil] : [nil, nil]
      end

      # Default GitHub token sourced from environment.
      # @return [String, nil]
      def default_token
        ENV["GITHUB_TOKEN"] || ENV["GH_TOKEN"]
      end

      # --- GitLab support ---

      # Raw origin URL string from git config
      # @return [String, nil]
      def origin_url
        out, status = Open3.capture2("git", "config", "--get", "remote.origin.url")
        status.success? ? out.strip : nil
      end

      # Parse GitLab owner/repo from origin if pointing to gitlab.com
      # @return [Array(String, String), nil]
      def repo_info_gitlab
        url = origin_url
        return unless url

        parse_hosted_repo(url, "gitlab.com")
      end

      # Default GitLab token from environment
      # @return [String, nil]
      def default_gitlab_token
        ENV["GITLAB_TOKEN"] || ENV["GL_TOKEN"]
      end

      # Fetch the latest pipeline for a branch on GitLab
      # @param owner [String]
      # @param repo [String]
      # @param branch [String, nil]
      # @param host [String]
      # @param token [String, nil]
      # @return [Hash{String=>String,Integer}, nil]
      def gitlab_latest_pipeline(owner:, repo:, branch: nil, host: "gitlab.com", token: default_gitlab_token)
        return unless owner && repo

        b = branch || current_branch
        return unless b

        project = URI.encode_www_form_component("#{owner}/#{repo}")
        uri = URI("https://#{host}/api/v4/projects/#{project}/pipelines?ref=#{URI.encode_www_form_component(b)}&per_page=1")
        req = Net::HTTP::Get.new(uri)
        req["User-Agent"] = "kettle-dev/ci-helpers"
        req["PRIVATE-TOKEN"] = token if token && !token.empty?
        res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
        return unless res.is_a?(Net::HTTPSuccess)

        data = JSON.parse(res.body)
        return unless data.is_a?(Array)

        pipe = data.first
        return unless pipe.is_a?(Hash)

        # Attempt to enrich with failure_reason by querying the single pipeline endpoint
        begin
          if pipe["id"]
            detail_uri = URI("https://#{host}/api/v4/projects/#{project}/pipelines/#{pipe["id"]}")
            dreq = Net::HTTP::Get.new(detail_uri)
            dreq["User-Agent"] = "kettle-dev/ci-helpers"
            dreq["PRIVATE-TOKEN"] = token if token && !token.empty?
            dres = Net::HTTP.start(detail_uri.hostname, detail_uri.port, use_ssl: true) { |http| http.request(dreq) }
            if dres.is_a?(Net::HTTPSuccess)
              det = JSON.parse(dres.body)
              pipe["failure_reason"] = det["failure_reason"] if det.is_a?(Hash)
              pipe["status"] = det["status"] if det["status"]
              pipe["web_url"] = det["web_url"] if det["web_url"]
            end
          end
        rescue => e
          Kettle::Dev.debug_error(e, __method__)
          # ignore enrichment errors; fall back to basic fields
        end
        {
          "status" => pipe["status"],
          "web_url" => pipe["web_url"],
          "id" => pipe["id"],
          "failure_reason" => pipe["failure_reason"]
        }
      rescue => e
        Kettle::Dev.debug_error(e, __method__)
        nil
      end

      # Whether a GitLab pipeline has succeeded
      # @param pipeline [Hash, nil]
      # @return [Boolean]
      def gitlab_success?(pipeline)
        pipeline && pipeline["status"] == "success"
      end

      # Whether a GitLab pipeline has failed
      # @param pipeline [Hash, nil]
      # @return [Boolean]
      def gitlab_failed?(pipeline)
        pipeline && pipeline["status"] == "failed"
      end

      # Parse owner/repo from common hosted Git remote URL shapes.
      # @param url [String, nil]
      # @param host [String]
      # @return [Array(String, String), nil]
      def parse_hosted_repo(url, host)
        return unless url

        if url =~ %r{\Agit@#{Regexp.escape(host)}:(.+?)/(.+?)(?:\.git)?\z}
          return [Regexp.last_match(1), Regexp.last_match(2).sub(/\.git\z/, "")]
        end

        uri = URI.parse(url)
        return unless uri.host == host

        path = uri.path.to_s.sub(%r{\A/}, "")
        owner, repo = path.split("/", 2)
        return unless owner && repo && !owner.empty? && !repo.empty?

        [owner, repo.sub(/\.git\z/, "")]
      rescue URI::InvalidURIError
        nil
      end
    end
  end
end
