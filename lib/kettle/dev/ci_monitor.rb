# frozen_string_literal: true

# External stdlib
require "uri"
require "json"
require "net/http"
require "kettle/ndjson"

module Kettle
  module Dev
    # CIMonitor centralizes CI monitoring logic (GitHub Actions and GitLab pipelines)
    # so it can be reused by both kettle-release and Rake tasks (e.g., ci:act).
    #
    # Public API is intentionally small and based on environment/project introspection
    # via CIHelpers, matching the behavior historically implemented in ReleaseCLI.
    module CIMonitor
      module_function

      # Abort helper (delegates through ExitAdapter so specs can trap exits)
      def abort(msg)
        Kettle::Dev::ExitAdapter.abort(msg)
      end
      module_function :abort

      # Small helper to map CI run status/conclusion to an emoji.
      # Reused by ci:act and release summary.
      # @param status [String, nil]
      # @param conclusion [String, nil]
      # @return [String]
      def status_emoji(status, conclusion)
        case status.to_s
        when "queued" then "⏳️"
        when "in_progress", "running" then "👟"
        when "completed"
          (conclusion.to_s == "success") ? "✅" : "🍅"
        else
          # Some APIs report only a final state string like "success"/"failed"
          return "✅" if conclusion.to_s == "success" || status.to_s == "success"
          return "🍅" if conclusion.to_s == "failure" || status.to_s == "failed"

          "⏳️"
        end
      end
      module_function :status_emoji

      # Monitor both GitHub and GitLab CI for the current project/branch.
      # This mirrors ReleaseCLI behavior and returns false when failures are
      # tolerated through K_RELEASE_CI_CONTINUE.
      #
      # @param restart_hint [String] guidance command shown on failure
      # @param time_limit [Numeric, String, nil] optional soft CI time limit in seconds
      # @param required_workflows [Array<String>, String, nil] optional required test workflows for time-limit bypass
      # @return [Boolean] whether all configured CI providers passed
      def monitor_all!(restart_hint: "bundle exec kettle-release --start-step 10", workflows: nil, keepalive: nil, event_recorder: nil, time_limit: nil, required_workflows: nil, **options)
        clear_warnings!
        resolved_limit = resolve_time_limit(time_limit)
        deadline = resolved_limit ? (monotonic_time + resolved_limit) : nil
        # Rate limiting is recoverable: when the GitHub monitor parks for the
        # quota reset it returns :rate_limited and we re-enter it. GitLab has
        # no equivalent, so only the GitHub result drives the retry.
        results = nil
        loop do
          gh_result = monitor_github_internal!(
            restart_hint: restart_hint,
            workflows: workflows,
            keepalive: keepalive,
            event_recorder: event_recorder,
            deadline: deadline,
            time_limit: resolved_limit,
            required_workflows: required_workflows
          )
          gl_result = if gh_result == :rate_limited
            nil
          else
            monitor_gitlab_internal!(
              restart_hint: restart_hint,
              keepalive: keepalive,
              event_recorder: event_recorder,
              deadline: deadline,
              time_limit: resolved_limit,
              github_passed: gh_result == true
            )
          end
          results = [gh_result, gl_result]
          break unless results.first == :rate_limited
        end
        abort("CI configuration not detected (GitHub or GitLab). Ensure CI is configured and remotes point to the correct hosts.") if results.all?(&:nil?)

        results.all? { |result| result != false }
      end

      WARNINGS_THREAD_KEY = :kettle_dev_ci_monitor_warnings

      def clear_warnings!
        Thread.current[WARNINGS_THREAD_KEY] = []
      end
      module_function :clear_warnings!

      def record_warning(kind:, message:)
        warnings = (Thread.current[WARNINGS_THREAD_KEY] ||= [])
        entry = {kind: kind.to_s, message: message.to_s}
        warnings << entry unless warnings.include?(entry)
        entry
      end
      module_function :record_warning

      def take_warnings
        warnings = Array(Thread.current[WARNINGS_THREAD_KEY]).dup
        Thread.current[WARNINGS_THREAD_KEY] = []
        warnings
      end
      module_function :take_warnings

      def continue_ci_failures?
        !!(Kettle::Dev::ENV_TRUE_RE =~ ENV.fetch("K_RELEASE_CI_CONTINUE", "false"))
      end
      module_function :continue_ci_failures?

      # Public wrapper to monitor GitLab pipeline with abort-on-failure semantics.
      # Matches RBS and call sites expecting ::monitor_gitlab!
      # Returns false when GitLab is not configured for this repo/branch.
      # @param restart_hint [String]
      # @return [Boolean]
      def monitor_gitlab!(restart_hint: "bundle exec kettle-release --start-step 10")
        result = monitor_gitlab_internal!(restart_hint: restart_hint)
        result.nil? ? false : result
      end
      module_function :monitor_gitlab!

      # Non-aborting collection across GH and GL, returning a compact results hash.
      # Results format:
      # ```ruby
      #   {
      #     github: [ {workflow: "file.yml", status: "completed", conclusion: "success"|"failure"|nil, url: String} ],
      #     gitlab: { status: "success"|"failed"|"blocked"|"unknown"|nil, url: String }
      #   }
      # ```
      # @return [Hash]
      def collect_all
        results = {github: [], gitlab: nil}
        begin
          gh = collect_github
          results[:github] = gh if gh
        rescue => e
          Kettle::Dev.debug_error(e, __method__)
        end
        begin
          gl = collect_gitlab
          results[:gitlab] = gl if gl
        rescue => e
          Kettle::Dev.debug_error(e, __method__)
        end
        results
      end
      module_function :collect_all

      # Print a concise summary like ci:act and return whether everything is green.
      # @param results [Hash]
      # @return [Boolean] true when all checks passed or were unknown, false when any failed
      def summarize_results(results)
        all_ok = true
        gh_items = results[:github] || []
        unless gh_items.empty?
          puts "GitHub Actions:"
          gh_items.each do |item|
            emoji = status_emoji(item[:status], item[:conclusion])
            details = [item[:status], item[:conclusion]].compact.join("/")
            wf = item[:workflow]
            puts "  - #{wf}: #{emoji} (#{details}) #{"-> #{item[:url]}" if item[:url]}"
            all_ok &&= (item[:conclusion] == "success")
          end
        end
        gl = results[:gitlab]
        if gl
          status = if gl[:status] == "success"
            "success"
          else
            ((gl[:status] == "failed") ? "failure" : nil)
          end
          emoji = status_emoji(gl[:status], status)
          details = gl[:status].to_s
          puts "GitLab Pipeline: #{emoji} (#{details}) #{"-> #{gl[:url]}" if gl[:url]}"
          all_ok &&= (gl[:status] != "failed")
        end
        all_ok
      end
      module_function :summarize_results

      # Prompt user to continue or quit when failures are present; otherwise return.
      # Designed for kettle-release.
      # @param restart_hint [String]
      # @return [void]
      def monitor_and_prompt_for_release!(restart_hint: "bundle exec kettle-release --start-step 10")
        results = collect_all
        any_checks = !(results[:github].nil? || results[:github].empty?) || !!results[:gitlab]
        abort("CI configuration not detected (GitHub or GitLab). Ensure CI is configured and remotes point to the correct hosts.") unless any_checks

        ok = summarize_results(results)
        return if ok

        # Non-interactive environments default to quitting unless explicitly allowed
        env_val = ENV.fetch("K_RELEASE_CI_CONTINUE", "false")
        non_interactive_continue = !!(Kettle::Dev::ENV_TRUE_RE =~ env_val)
        if !$stdin.tty?
          abort("CI checks reported failures. Fix and restart from CI validation (#{restart_hint}).") unless non_interactive_continue
          puts "CI checks reported failures, but continuing due to K_RELEASE_CI_CONTINUE=true."
          return
        end

        # Prompt exactly once; avoid repeated printing in case of unexpected input buffering.
        # Accept c/continue to proceed or q/quit to abort. Any other input defaults to quit with a message.
        print("One or more CI checks failed. (c)ontinue or (q)uit? ")
        ans = Kettle::Dev::InputAdapter.gets
        if ans.nil?
          abort("Aborting (no input available). Fix CI, then restart with: #{restart_hint}")
        end
        ans = ans.strip.downcase
        if ans == "c" || ans == "continue"
          puts "Continuing release despite CI failures."
        elsif ans == "q" || ans == "quit"
          abort("Aborting per user choice. Fix CI, then restart with: #{restart_hint}")
        else
          abort("Unrecognized input '#{ans}'. Aborting. Fix CI, then restart with: #{restart_hint}")
        end
      end
      module_function :monitor_and_prompt_for_release!

      # --- Collectors ---
      def collect_github
        root = Kettle::Dev::CIHelpers.ci_project_root
        workflows = Kettle::Dev::CIHelpers.workflows_list(root)
        gh_remote = preferred_github_remote
        return unless gh_remote && !workflows.empty?

        branch = Kettle::Dev::CIHelpers.current_branch
        abort("Could not determine current branch for CI checks.") unless branch

        url = remote_url(gh_remote)
        owner, repo = parse_github_owner_repo(url)
        return unless owner && repo

        total = workflows.size
        return [] if total.zero?

        puts "Checking GitHub Actions workflows on #{branch} (#{owner}/#{repo}) via remote '#{gh_remote}'"
        pbar = if defined?(ProgressBar)
          ProgressBar.create(title: "GHA", total: total, format: "%t %b %c/%C", length: 30)
        end
        # Initial sleep same as aborting path
        begin
          initial_sleep = Integer(ENV["K_RELEASE_CI_INITIAL_SLEEP"])
        rescue
          initial_sleep = nil
        end
        sleep((initial_sleep && initial_sleep >= 0) ? initial_sleep : 3)

        results = {}
        idx = 0
        loop do
          wf = workflows[idx]
          run = Kettle::Dev::CIHelpers.latest_run(owner: owner, repo: repo, workflow_file: wf, branch: branch)
          if run
            if Kettle::Dev::CIHelpers.success?(run)
              unless results[wf]
                status = run["status"] || "completed"
                conclusion = run["conclusion"] || "success"
                results[wf] = {workflow: wf, status: status, conclusion: conclusion, url: run["html_url"]}
                pbar&.increment
              end
            elsif Kettle::Dev::CIHelpers.failed?(run)
              unless results[wf]
                results[wf] = {workflow: wf, status: run["status"], conclusion: run["conclusion"] || "failure", url: run["html_url"] || "https://github.com/#{owner}/#{repo}/actions/workflows/#{wf}"}
                pbar&.increment
              end
            end
          end
          break if results.size == total

          idx = (idx + 1) % total
          sleep(1)
        end
        pbar&.finish unless pbar&.finished?
        results.values
      end
      module_function :collect_github

      def collect_gitlab
        root = Kettle::Dev::CIHelpers.ci_project_root
        gitlab_ci = File.exist?(File.join(root, ".gitlab-ci.yml"))
        gl_remote = gitlab_remote_candidates.first
        return unless gitlab_ci && gl_remote

        branch = Kettle::Dev::CIHelpers.current_branch
        abort("Could not determine current branch for CI checks.") unless branch

        owner, repo = Kettle::Dev::CIHelpers.repo_info_gitlab
        return unless owner && repo

        puts "Checking GitLab pipeline on #{branch} (#{owner}/#{repo}) via remote '#{gl_remote}'"
        pbar = if defined?(ProgressBar)
          ProgressBar.create(title: "GL", total: 1, format: "%t %b %c/%C", length: 30)
        end
        result = {status: "unknown", url: nil}
        loop do
          pipe = Kettle::Dev::CIHelpers.gitlab_latest_pipeline(owner: owner, repo: repo, branch: branch)
          if pipe
            result[:url] ||= pipe["web_url"] || "https://gitlab.com/#{owner}/#{repo}/-/pipelines"
            if Kettle::Dev::CIHelpers.gitlab_success?(pipe)
              result[:status] = "success"
              pbar&.increment unless pbar&.finished?
            elsif Kettle::Dev::CIHelpers.gitlab_failed?(pipe)
              reason = (pipe["failure_reason"] || "").to_s
              if /insufficient|quota|minute/i.match?(reason)
                result[:status] = "unknown"
                pbar&.finish unless pbar&.finished?
              else
                result[:status] = "failed"
                pbar&.increment unless pbar&.finished?
              end
            elsif pipe["status"] == "blocked"
              result[:status] = "blocked"
              pbar&.finish unless pbar&.finished?
            end
            break
          end
          sleep(1)
        end
        pbar&.finish unless pbar&.finished?
        result
      end
      module_function :collect_gitlab

      def monitor_github_internal!(restart_hint:, workflows: nil, keepalive: nil, event_recorder: nil, deadline: nil, time_limit: nil, required_workflows: nil)
        root = Kettle::Dev::CIHelpers.ci_project_root
        workflows = Array(workflows).empty? ? Kettle::Dev::CIHelpers.workflows_list(root) : Array(workflows)
        gh_remote = preferred_github_remote
        return unless gh_remote && !workflows.empty?

        branch = Kettle::Dev::CIHelpers.current_branch
        abort("Could not determine current branch for CI checks.") unless branch

        url = remote_url(gh_remote)
        owner, repo = parse_github_owner_repo(url)
        return unless owner && repo

        total = workflows.size
        abort("No GitHub workflows found under .github/workflows; aborting.") if total.zero?

        head_sha = Kettle::Dev::CIHelpers.current_head_sha
        abort("Could not determine local HEAD SHA for GitHub Actions checks.") unless head_sha && !head_sha.empty?

        owner, repo = preflight_github_ci!(
          root: root,
          workflows: workflows,
          gh_remote: gh_remote,
          url: url,
          owner: owner,
          repo: repo,
          branch: branch,
          head_sha: head_sha,
          restart_hint: restart_hint,
          event_recorder: event_recorder
        )

        passed = {}
        failed = {}
        started = {}
        last_status = {}
        emit_ci_monitor_event(
          event_recorder,
          action: "github_discover",
          status: "started",
          provider: "github",
          remote: gh_remote,
          owner: owner,
          repo: repo,
          branch: branch,
          head_sha: head_sha,
          workflows: workflows,
          total: total
        )
        puts "Ensuring GitHub Actions workflows pass on #{branch} (#{owner}/#{repo}) via remote '#{gh_remote}'"
        puts "Waiting for GitHub Actions runs to start for HEAD #{head_sha[0, 12]}."
        emit_ci_monitor_event(
          event_recorder,
          action: "github_wait",
          status: "started",
          provider: "github",
          branch: branch,
          head_sha: head_sha,
          completed: 0,
          total: total
        )
        pbar = if defined?(ProgressBar)
          ProgressBar.create(title: "CI", total: total, format: "%t %b %c/%C", length: 30)
        end
        # Small initial delay to allow GitHub to register the newly pushed commit and enqueue workflows.
        # Configurable via K_RELEASE_CI_INITIAL_SLEEP (seconds); defaults to 3s.

        initial_sleep = begin
          Integer(ENV["K_RELEASE_CI_INITIAL_SLEEP"])
        rescue
          nil
        end

        sleep((initial_sleep && initial_sleep >= 0) ? initial_sleep : 3)
        start_timeout = github_start_timeout
        start_timeout = [start_timeout, time_limit.to_i].min if time_limit&.positive?
        poll_interval = github_poll_interval
        start_deadline = monotonic_time + start_timeout
        start_deadline = [start_deadline, deadline].min if deadline
        keepalive_timer = keepalive_timer(keepalive)
        all_started_emitted = false
        # Job-level failure detection polls one jobs endpoint per in-flight
        # workflow per cycle; on big matrices that multiplies request volume.
        # Gate it to once per K_RELEASE_CI_JOBS_POLL_INTERVAL seconds
        # (default 60) so run-level polling carries the fast loop and jobs
        # checks stay a bounded add-on.
        jobs_poll_interval = begin
          Float(ENV["K_RELEASE_CI_JOBS_POLL_INTERVAL"])
        rescue
          nil
        end
        jobs_poll_interval = (jobs_poll_interval && jobs_poll_interval >= 0) ? jobs_poll_interval : 60.0
        last_jobs_poll = 0.0
        last_waiting_remaining = nil
        loop do
          keepalive_timer.call

          # Poll each unfinished workflow once per cycle. Polling one workflow
          # per sleep made the global start timeout dependent on workflow order:
          # late-dispatched workflows could be checked only once before timing
          # out, while completed workflows consumed the remaining polls.
          pending_workflows = workflows.reject { |candidate| passed[candidate] || failed[candidate] }
          break if pending_workflows.empty?

          completed = passed.size + failed.size
          batch_runs = Kettle::Dev::CIHelpers.latest_runs_for_head(owner: owner, repo: repo, head_sha: head_sha)
          pending_workflows.each do |wf|
            keepalive_timer.call
            run = if batch_runs
              batch_runs[wf]
            else
              Kettle::Dev::CIHelpers.latest_run(owner: owner, repo: repo, workflow_file: wf, branch: branch, require_head: true, head_sha: head_sha)
            end
            completed_workflow = nil
            if run
              last_status[wf] = run["status"].to_s unless run["status"].to_s.empty?
              unless started[wf]
                started[wf] = true
                emit_ci_monitor_event(
                  event_recorder,
                  action: "github_workflow",
                  status: "started",
                  provider: "github",
                  workflow: wf,
                  url: run["html_url"],
                  run_status: run["status"],
                  conclusion: run["conclusion"],
                  completed: passed.size + failed.size,
                  total: total
                )
              end
              if started.size == total && !all_started_emitted
                all_started_emitted = true
                emit_ci_monitor_event(
                  event_recorder,
                  action: "github_started",
                  status: "ok",
                  provider: "github",
                  completed: passed.size + failed.size,
                  total: total,
                  started: started.size
                )
              end
              # macOS/Windows matrix lanes are slow and must not gate a release:
              # judge the run by its remaining jobs when it hasn't succeeded outright.
              verdict = nil
              verdict_job = nil
              unless Kettle::Dev::CIHelpers.success?(run) || passed[wf] || failed[wf]
                run_done = run["status"] == "completed"
                if run_done || monotonic_time - last_jobs_poll >= jobs_poll_interval
                  last_jobs_poll = monotonic_time unless run_done
                  jobs = Kettle::Dev::CIHelpers.run_jobs(owner: owner, repo: repo, run_id: run["id"])
                  verdict, verdict_job = Kettle::Dev::CIHelpers.release_jobs_verdict(jobs, run_completed: run_done)
                end
              end
              if Kettle::Dev::CIHelpers.success?(run) || verdict == :passed
                unless passed[wf] || failed[wf]
                  passed[wf] = true
                  completed_workflow = wf
                  pbar&.increment
                  emit_ci_monitor_event(
                    event_recorder,
                    action: "github_workflow",
                    status: "ok",
                    provider: "github",
                    workflow: wf,
                    url: run["html_url"],
                    run_status: run["status"],
                    conclusion: run["conclusion"],
                    completed: passed.size + failed.size,
                    total: total
                  )
                end
              elsif !failed[wf]
                # Detect a failure at the JOB level while the run is still
                # in_progress: a large matrix keeps the run-level status
                # pending for many minutes after its first job has already
                # concluded failure, but an operator watching the Actions UI
                # sees the red job immediately. Abort as soon as any job is
                # definitively red so the release stops burning minutes that
                # a re-run will have to spend anyway.
                # Verdict :failed comes from non-slow jobs only; with no verdict a
                # completed-failed run is only fatal if it has no job detail at all.
                run_failed = Kettle::Dev::CIHelpers.failed?(run) && verdict.nil?
                failed_job = verdict_job
                next unless run_failed || failed_job

                puts
                wf_url = run["html_url"] || "https://github.com/#{owner}/#{repo}/actions/workflows/#{wf}"
                failed_job_note = failed_job ? " (job: #{failed_job["name"]})" : ""
                wf_url = failed_job["html_url"] if failed_job && failed_job["html_url"]
                emit_ci_monitor_event(
                  event_recorder,
                  action: "github_workflow",
                  status: "failed",
                  provider: "github",
                  workflow: wf,
                  url: wf_url,
                  run_status: run["status"],
                  conclusion: run["conclusion"],
                  failed_job: failed_job && failed_job["name"],
                  # Count this failure as completed so the progress count never
                  # moves backwards relative to the following tick/complete events.
                  completed: passed.size + failed.size + 1,
                  total: total,
                  reason: "Workflow failed#{failed_job_note}"
                )
                unless continue_ci_failures?
                  abort("Workflow failed#{failed_job_note}: #{wf} -> #{wf_url} Fix the workflow, then restart this tool from CI validation with: #{restart_hint}")
                end

                failed[wf] = true
                pbar&.increment
                puts "Continuing CI monitoring despite #{wf} failure because K_RELEASE_CI_CONTINUE=true."
              end
            end
            completed = passed.size + failed.size
            remaining = workflows.reject { |candidate| passed[candidate] || failed[candidate] }
            last_waiting_remaining = remaining
            emit_ci_monitor_event(
              event_recorder,
              action: "github_tick",
              status: "started",
              provider: "github",
              workflow: wf,
              run_status: run && run["status"],
              conclusion: run && run["conclusion"],
              completed_workflow: completed_workflow,
              remaining: remaining,
              completed: completed,
              total: total,
              started: started.size
            )
          end
          break if completed == total
          remaining = workflows.reject { |candidate| passed[candidate] || failed[candidate] }
          if !remaining.empty? && remaining != last_waiting_remaining
            last_waiting_remaining = remaining
            emit_ci_monitor_event(
              event_recorder,
              action: "github_tick",
              status: "started",
              provider: "github",
              workflow: remaining.first,
              remaining: remaining,
              completed: completed,
              total: total,
              started: started.size
            )
          end
          if deadline && monotonic_time >= deadline
            return handle_github_time_limit!(
              workflows: workflows,
              passed: passed,
              failed: failed,
              last_status: last_status,
              time_limit: time_limit,
              required_workflows: required_workflows,
              restart_hint: restart_hint,
              pbar: pbar,
              event_recorder: event_recorder
            )
          end
          if started.size < total && monotonic_time >= start_deadline
            missing = (workflows - started.keys).join(", ")
            puts
            emit_ci_monitor_event(
              event_recorder,
              action: "github_timeout",
              status: "failed",
              provider: "github",
              missing: workflows - started.keys,
              head_sha: head_sha,
              total: total,
              completed: passed.size + failed.size,
              reason: "Timed out waiting for workflows to start"
            )
            abort("Timed out after #{start_timeout}s waiting for GitHub Actions workflows to start for HEAD #{head_sha[0, 12]}: #{missing}. Confirm GitHub Actions started, then restart this tool from CI validation with: #{restart_hint}")
          end

          sleep(poll_interval)
        end
        pbar&.finish unless pbar&.finished?
        emit_ci_monitor_event(
          event_recorder,
          action: "github_complete",
          status: failed.empty? ? "ok" : "failed",
          provider: "github",
          workflows: workflows,
          completed: passed.size + failed.size,
          total: total,
          failed: failed.keys
        )
        if failed.empty?
          puts "\nAll GitHub workflows passing (#{passed.size}/#{total})."
        else
          puts "\nGitHub workflows completed with failures (#{passed.size}/#{total} passed); continuing because K_RELEASE_CI_CONTINUE=true."
        end
        failed.empty?
      rescue Kettle::Dev::CIRateLimitError => error
        # Rate limiting is recoverable: park until the quota resets, emit an
        # event, then re-enter the same monitor (the caller wraps this method
        # in a retry loop keyed on the :rate_limited return value).
        pbar&.finish unless pbar&.finished?
        reset_at = (error.respond_to?(:reset_at) && error.reset_at) ? error.reset_at : (Time.now.utc + 60)
        wait = [(reset_at - Time.now.utc).ceil, 1].max
        puts "\n#{error.message}; waiting #{wait}s before retrying."
        emit_ci_monitor_event(
          event_recorder,
          action: "github_rate_limited",
          status: "started",
          provider: "github",
          reset_at: reset_at.utc.strftime("%H:%M:%SZ"),
          wait_seconds: wait,
          head_sha: head_sha
        )
        sleep(wait)
        :rate_limited
      rescue Kettle::Dev::CIConfigurationError => error
        pbar&.finish unless pbar&.finished?
        emit_ci_monitor_event(
          event_recorder,
          action: "github_preflight",
          status: "failed",
          provider: "github",
          head_sha: head_sha,
          reason: error.message
        )
        abort(error.message)
      end
      module_function :monitor_github_internal!

      # Run fast preflight checks before entering the 300s workflow-start poll
      # loop so expected irrecoverable states (broken workflow YAML, unpushed
      # commits, nonexistent 404 repo, redirected remote, branch trigger
      # mismatch, disabled Actions or workflows) are handled immediately.
      # Returns the canonical [owner, repo] pair (following permanent redirects).
      def preflight_github_ci!(root:, workflows:, gh_remote:, url:, owner:, repo:, branch:, head_sha:, restart_hint:, event_recorder: nil, **options)
        workflow_docs = Kettle::Dev::CIHelpers.validate_workflow_yaml!(root: root, workflows: workflows)
        remote_commit_confirmed = check_github_commit_pushed!(gh_remote: gh_remote, branch: branch, head_sha: head_sha)

        repo_info = Kettle::Dev::CIHelpers.github_repo_info(owner: owner, repo: repo)
        if repo_info && repo_info["redirected"]
          canonical_full_name = repo_info["full_name"].to_s
          new_owner, new_repo = canonical_full_name.split("/", 2)
          if new_owner && new_repo && !new_owner.empty? && !new_repo.empty? &&
              canonical_full_name.casecmp("#{owner}/#{repo}") != 0
            canonical_url = Kettle::Dev::CIHelpers.rewrite_github_remote_url(url, new_owner, new_repo)
            fix_cmd = "git remote set-url #{gh_remote} #{canonical_url}"
            msg = "Remote '#{gh_remote}' points to #{owner}/#{repo}, which permanently redirected to #{new_owner}/#{new_repo}. " \
              "Update it with: #{fix_cmd}"
            warn("WARNING: #{msg}")
            record_warning(kind: "ci_remote_redirect", message: msg)
            emit_ci_monitor_event(
              event_recorder,
              action: "github_remote_redirect",
              status: "warning",
              provider: "github",
              remote: gh_remote,
              from: "#{owner}/#{repo}",
              to: "#{new_owner}/#{new_repo}",
              recommended_command: fix_cmd,
              reason: msg
            )
            owner = new_owner
            repo = new_repo
          end
        end

        default_branch = repo_info && repo_info["default_branch"]
        Kettle::Dev::CIHelpers.validate_workflow_triggers!(
          documents: workflow_docs,
          branch: branch,
          default_branch: default_branch
        )

        if repo_info
          unless remote_commit_confirmed
            commit_exists = Kettle::Dev::CIHelpers.github_commit_exists?(owner: owner, repo: repo, head_sha: head_sha)
            if commit_exists == false
              raise(
                Kettle::Dev::CIConfigurationError,
                "Commit #{head_sha[0, 12]} does not exist on GitHub (#{owner}/#{repo}). " \
                  "Push branch '#{branch}' to '#{gh_remote}' (or resume from step 9: bundle exec kettle-release --start-step 9) before monitoring CI."
              )
            end
          end

          perms = Kettle::Dev::CIHelpers.github_actions_permissions(owner: owner, repo: repo)
          if perms.is_a?(Hash) && perms["enabled"] == false
            raise(
              Kettle::Dev::CIConfigurationError,
              "GitHub Actions is disabled for #{owner}/#{repo}. " \
                "Enable Actions in repository settings, then restart from CI validation with: #{restart_hint}"
            )
          end

          remote_workflows = Kettle::Dev::CIHelpers.github_actions_workflows(owner: owner, repo: repo)
          if remote_workflows.is_a?(Array)
            by_path = {}
            remote_workflows.each { |entry| by_path[entry["path"].to_s] = entry if entry.is_a?(Hash) }
            disabled = workflows.each_with_object([]) do |wf, list|
              entry = by_path[".github/workflows/#{wf}"]
              next unless entry

              state = entry["state"].to_s
              list << "#{wf} (#{state})" if !state.empty? && state != "active"
            end
            unless disabled.empty?
              raise(
                Kettle::Dev::CIConfigurationError,
                "GitHub Actions workflow(s) are disabled for #{owner}/#{repo}: #{disabled.join(", ")}. " \
                  "Re-enable them in GitHub Actions, then restart from CI validation with: #{restart_hint}"
              )
            end
          end
        end

        [owner, repo]
      end
      module_function :preflight_github_ci!

      # Check via git ls-remote + rev-list whether local HEAD has unpushed commits
      # relative to gh_remote/branch. Returns true when remote_sha == head_sha,
      # false when unknown, and raises CIConfigurationError when definitively ahead.
      def check_github_commit_pushed!(gh_remote:, branch:, head_sha:)
        adapter = Kettle::Dev::GitAdapter.new
        out, ok = adapter.capture(["ls-remote", gh_remote, "refs/heads/#{branch}"])
        return false unless ok

        remote_sha = out.to_s.strip.split(/\s+/).first
        return false unless remote_sha&.match?(/\A[0-9a-f]{40}\z/i)
        return true if remote_sha == head_sha

        ahead_out, ahead_ok = adapter.capture(["rev-list", "--count", "#{remote_sha}..#{head_sha}"])
        ahead_count = ahead_out.to_s.strip.to_i
        if ahead_ok && ahead_count.positive?
          raise(
            Kettle::Dev::CIConfigurationError,
            "Local HEAD #{head_sha[0, 12]} is #{ahead_count} commit(s) ahead of #{gh_remote}/#{branch} " \
              "(#{remote_sha[0, 12]}) and has not been pushed. " \
              "Push your commits or resume from step 9 (bundle exec kettle-release --start-step 9) before monitoring CI."
          )
        end

        false
      rescue Kettle::Dev::CIConfigurationError
        raise
      rescue => error
        Kettle::Dev.debug_error(error, __method__)
        false
      end
      module_function :check_github_commit_pushed!

      def monotonic_time
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
      module_function :monotonic_time

      def github_start_timeout
        seconds = begin
          Integer(ENV["K_RELEASE_CI_START_TIMEOUT"])
        rescue
          nil
        end
        (seconds && seconds >= 0) ? seconds : 300
      end
      module_function :github_start_timeout

      def github_poll_interval
        seconds = begin
          Float(ENV["K_RELEASE_CI_POLL_INTERVAL"])
        rescue
          nil
        end
        (seconds && seconds >= 0) ? seconds : 5
      end
      module_function :github_poll_interval

      def keepalive_timer(keepalive)
        interval = keepalive_interval
        last_run = nil
        lambda do
          if keepalive
            now = monotonic_time
            if !last_run || (now - last_run) >= interval
              keepalive.call
              last_run = now
            end
          end
        end
      end
      module_function :keepalive_timer

      def keepalive_interval
        seconds = begin
          Float(ENV["KETTLE_RELEASE_SECRET_KEEPALIVE_INTERVAL"])
        rescue
          nil
        end
        (seconds && seconds >= 0) ? seconds : 240.0
      end
      module_function :keepalive_interval

      def resolve_time_limit(explicit = nil)
        raw = explicit.nil? ? ENV["K_RELEASE_CI_TIME_LIMIT"] : explicit
        return nil if raw.nil? || raw.to_s.strip.empty?

        seconds = Float(raw)
        seconds.positive? ? seconds : nil
      rescue ArgumentError, TypeError
        nil
      end
      module_function :resolve_time_limit

      def normalize_required_workflows(value)
        raw = value.nil? ? ENV["K_RELEASE_CI_REQUIRED_WORKFLOWS"] : value
        entries = case raw
        when Array
          raw
        when String
          raw.split(",")
        else
          []
        end
        entries.map { |entry| entry.to_s.strip }.reject(&:empty?).map do |entry|
          entry.match?(/\.ya?ml\z/i) ? entry : "#{entry}.yml"
        end.uniq
      end
      module_function :normalize_required_workflows

      def evaluate_time_limit_gate(workflows:, passed:, failed:, required_workflows: nil)
        return [false, "one or more workflows failed"] unless failed.empty?

        explicit = normalize_required_workflows(required_workflows)
        unless explicit.empty?
          matching = explicit & workflows
          return [false, "none of the required workflows (#{explicit.join(", ")}) exist in this repo"] if matching.empty?

          missing = matching.reject { |wf| passed[wf] }
          return [true, matching.join(", ")] if missing.empty?

          return [false, "required workflow(s) did not pass in time: #{missing.join(", ")}"]
        end

        test_wfs = workflows.select { |wf| Kettle::Dev::CIHelpers.test_workflow?(wf) }
        return [false, "no test-suite workflows matched the allow-list (fail-closed)"] if test_wfs.empty?

        if workflows.include?("current.yml")
          return [true, "current.yml"] if passed["current.yml"]

          return [false, "current.yml did not pass in time"]
        end

        passed_tests = test_wfs.select { |wf| passed[wf] }
        return [true, passed_tests.join(", ")] unless passed_tests.empty?

        [false, "no test-suite workflow passed in time (checked: #{test_wfs.join(", ")})"]
      end
      module_function :evaluate_time_limit_gate

      def handle_github_time_limit!(workflows:, passed:, failed:, last_status:, time_limit:, required_workflows:, restart_hint:, pbar:, event_recorder:)
        pbar&.finish unless pbar&.finished?
        ok, detail = evaluate_time_limit_gate(
          workflows: workflows,
          passed: passed,
          failed: failed,
          required_workflows: required_workflows
        )
        pending_wfs = workflows.reject { |wf| passed[wf] || failed[wf] }
        bypassed = pending_wfs.map { |wf| "#{wf} (#{last_status[wf] || "not_started"})" }
        limit_i = time_limit.to_i

        if ok
          msg = "CI time limit (#{limit_i}s) reached: #{passed.size}/#{workflows.size} passed " \
            "(test suite verified: #{detail}); bypassing unfinished workflow(s): #{bypassed.join(", ")}"
          warn("\nWARNING: #{msg}")
          record_warning(kind: "ci_time_limit_bypass", message: msg)
          emit_ci_monitor_event(
            event_recorder,
            action: "github_time_limit",
            status: "warning",
            provider: "github",
            time_limit: limit_i,
            passed: passed.keys,
            verified_tests: detail,
            bypassed: bypassed,
            completed: passed.size + failed.size,
            total: workflows.size,
            reason: msg
          )
          return true
        end

        msg = "CI time limit (#{limit_i}s) reached without required tests passing (#{detail}). " \
          "Unfinished: #{bypassed.join(", ")}. Fix or rerun CI, then restart with: #{restart_hint}"
        emit_ci_monitor_event(
          event_recorder,
          action: "github_time_limit",
          status: "failed",
          provider: "github",
          time_limit: limit_i,
          passed: passed.keys,
          pending: bypassed,
          completed: passed.size + failed.size,
          total: workflows.size,
          reason: msg
        )
        abort(msg) unless continue_ci_failures?

        puts "\n#{msg} Continuing because K_RELEASE_CI_CONTINUE=true."
        false
      end
      module_function :handle_github_time_limit!

      def monitor_gitlab_internal!(restart_hint:, keepalive: nil, event_recorder: nil, deadline: nil, time_limit: nil, github_passed: false)
        root = Kettle::Dev::CIHelpers.ci_project_root
        gitlab_ci = File.exist?(File.join(root, ".gitlab-ci.yml"))
        gl_remote = gitlab_remote_candidates.first
        return unless gitlab_ci && gl_remote

        branch = Kettle::Dev::CIHelpers.current_branch
        abort("Could not determine current branch for CI checks.") unless branch

        owner, repo = Kettle::Dev::CIHelpers.repo_info_gitlab
        return unless owner && repo

        emit_ci_monitor_event(
          event_recorder,
          action: "gitlab_discover",
          status: "started",
          provider: "gitlab",
          remote: gl_remote,
          owner: owner,
          repo: repo,
          branch: branch,
          total: 1
        )
        puts "Ensuring GitLab pipeline passes on #{branch} (#{owner}/#{repo}) via remote '#{gl_remote}'"
        pbar = if defined?(ProgressBar)
          ProgressBar.create(title: "CI", total: 1, format: "%t %b %c/%C", length: 30)
        end
        keepalive_timer = keepalive_timer(keepalive)
        pipeline_failed = false
        loop do
          keepalive_timer.call
          pipe = Kettle::Dev::CIHelpers.gitlab_latest_pipeline(owner: owner, repo: repo, branch: branch)
          if pipe
            pipe_url = pipe["web_url"] || "https://gitlab.com/#{owner}/#{repo}/-/pipelines"
            if Kettle::Dev::CIHelpers.gitlab_success?(pipe)
              pbar&.increment unless pbar&.finished?
              emit_ci_monitor_event(
                event_recorder,
                action: "gitlab_pipeline",
                status: "ok",
                provider: "gitlab",
                url: pipe_url,
                run_status: pipe["status"],
                completed: 1,
                total: 1
              )
              break
            elsif Kettle::Dev::CIHelpers.gitlab_failed?(pipe)
              # Special-case: if failure is due to exhausted minutes/insufficient quota, treat as unknown and continue
              reason = (pipe["failure_reason"] || "").to_s
              if /insufficient|quota|minute/i.match?(reason)
                puts "\nGitLab reports pipeline cannot run due to quota/minutes exhaustion. Result is unknown; continuing."
                pbar&.finish unless pbar&.finished?
                emit_ci_monitor_event(
                  event_recorder,
                  action: "gitlab_pipeline",
                  status: "skipped",
                  provider: "gitlab",
                  url: pipe_url,
                  run_status: pipe["status"],
                  reason: reason,
                  completed: 0,
                  total: 1
                )
              else
                puts
                emit_ci_monitor_event(
                  event_recorder,
                  action: "gitlab_pipeline",
                  status: "failed",
                  provider: "gitlab",
                  url: pipe_url,
                  run_status: pipe["status"],
                  reason: reason,
                  completed: 0,
                  total: 1
                )
                url = pipe_url
                unless continue_ci_failures?
                  abort("Pipeline failed: #{url} Fix the pipeline, then restart this tool from CI validation with: #{restart_hint}")
                end

                pipeline_failed = true
                pbar&.increment unless pbar&.finished?
                puts "GitLab pipeline failed; continuing because K_RELEASE_CI_CONTINUE=true."
              end
              break
            elsif pipe["status"] == "blocked"
              # Blocked pipeline (e.g., awaiting approvals) — treat as unknown and continue
              puts "\nGitLab pipeline is blocked. Result is unknown; continuing."
              pbar&.finish unless pbar&.finished?
              emit_ci_monitor_event(
                event_recorder,
                action: "gitlab_pipeline",
                status: "skipped",
                provider: "gitlab",
                url: pipe_url,
                run_status: pipe["status"],
                reason: "blocked",
                completed: 0,
                total: 1
              )
              break
            end
          end
          if deadline && monotonic_time >= deadline
            pbar&.finish unless pbar&.finished?
            limit_i = time_limit.to_i
            if github_passed
              msg = "GitLab pipeline still running at CI time limit (#{limit_i}s); proceeding because GitHub tests passed."
              warn("\nWARNING: #{msg}")
              record_warning(kind: "ci_time_limit_bypass", message: msg)
              emit_ci_monitor_event(
                event_recorder,
                action: "gitlab_time_limit",
                status: "warning",
                provider: "gitlab",
                time_limit: limit_i,
                completed: 0,
                total: 1,
                reason: msg
              )
              return true
            end
            msg = "GitLab pipeline did not complete within CI time limit (#{limit_i}s). Fix or rerun CI, then restart with: #{restart_hint}"
            emit_ci_monitor_event(
              event_recorder,
              action: "gitlab_time_limit",
              status: "failed",
              provider: "gitlab",
              time_limit: limit_i,
              completed: 0,
              total: 1,
              reason: msg
            )
            abort(msg) unless continue_ci_failures?
            puts "\n#{msg} Continuing because K_RELEASE_CI_CONTINUE=true."
            return false
          end
          sleep(1)
        end
        pbar&.finish unless pbar&.finished?
        emit_ci_monitor_event(
          event_recorder,
          action: "gitlab_complete",
          status: pipeline_failed ? "failed" : "ok",
          provider: "gitlab",
          completed: 1,
          total: 1,
          failed: pipeline_failed
        )
        puts pipeline_failed ? "\nGitLab pipeline failed; continuing because K_RELEASE_CI_CONTINUE=true." : "\nGitLab pipeline passing."
        !pipeline_failed
      end
      module_function :monitor_gitlab_internal!

      def emit_ci_monitor_event(event_recorder, action:, status:, provider:, **payload)
        mark = case status.to_s
        when "started"
          ">"
        when "ok", "skipped", "continued"
          "."
        when "failed", "warning"
          "!"
        else
          "?"
        end
        Kettle::Ndjson.emit_event(
          event_recorder,
          "ci_monitor",
          payload.merge(
            action: action,
            phase: "release",
            provider: provider,
            status: status,
            mark: mark
          )
        )
      end
      module_function :emit_ci_monitor_event

      # -- tiny wrappers around GitAdapter-like helpers used by ReleaseCLI --
      def remotes_with_urls
        Kettle::Dev::GitAdapter.new.remotes_with_urls
      end
      module_function :remotes_with_urls

      def remote_url(name)
        Kettle::Dev::GitAdapter.new.remote_url(name)
      end
      module_function :remote_url

      def github_remote_candidates
        remotes_with_urls.select { |n, u| u.include?("github.com") }.keys
      end
      module_function :github_remote_candidates

      def gitlab_remote_candidates
        remotes_with_urls.select { |n, u| u.include?("gitlab.com") }.keys
      end
      module_function :gitlab_remote_candidates

      def preferred_github_remote
        cands = github_remote_candidates
        return if cands.empty?

        explicit = cands.find { |n| n == "github" } || cands.find { |n| n == "gh" }
        return explicit if explicit
        return "origin" if cands.include?("origin")

        cands.first
      end
      module_function :preferred_github_remote

      def parse_github_owner_repo(url)
        Kettle::Dev::CIHelpers.parse_hosted_repo(url, "github.com") || [nil, nil]
      end
      module_function :parse_github_owner_repo
    end
  end
end
