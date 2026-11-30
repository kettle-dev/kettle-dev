# frozen_string_literal: true

require "net/http"
require "openssl"
require "timeout"
require "uri"

module Kettle
  module Dev
    # Cheap "can a consumer resolve this exact gem version from this registry"
    # checks, plus the single poller implementation shared by kettle-release
    # (one watch, local) and the family poll dispatcher (many watches).
    #
    # The old probe ran `bundler/inline` in a fresh GEM_HOME on every attempt,
    # i.e. a full resolve + download + install of the gem and its whole
    # dependency tree, per member, per attempt, all members at once. The
    # question being asked is only "has the registry published this version",
    # which Bundler itself answers from the compact index. So ask exactly that,
    # with two small HTTP requests, instead of reproducing a consumer install.
    module RegistryAvailability
      OPEN_TIMEOUT_SECONDS = 5
      READ_TIMEOUT_SECONDS = 10

      # Outcome of one registry question. +nil+ means "could not tell" and is
      # never read as "absent".
      module Checker
        module_function

        # True when the compact index lists +version+ for +gem_name+ AND the
        # .gem artifact is reachable. The index is what Bundler resolves from;
        # the artifact is what it then downloads, and a mirror can serve one
        # before the other.
        def visible?(gem_name, version, source:)
          return false unless index_lists_version?(gem_name, version, source: source)

          artifact_reachable?(gem_name, version, source: source)
        rescue SystemCallError, Timeout::Error, IOError, SocketError, OpenSSL::SSL::SSLError
          nil
        end

        # The index alone, for the push-target registry: it only has to answer
        # "did the push land", not "can a consumer download it yet".
        def published?(gem_name, version, source:)
          index_lists_version?(gem_name, version, source: source)
        rescue SystemCallError, Timeout::Error, IOError, SocketError, OpenSSL::SSL::SSLError
          nil
        end

        def index_lists_version?(gem_name, version, source:)
          response = get(URI("#{source.to_s.sub(%r{/+\z}, "")}/info/#{gem_name}"), head: false)
          return false unless response.is_a?(Net::HTTPSuccess)

          # Compact index: "<version>[-<platform>] <deps>|checksum:..." per line.
          response.body.to_s.each_line.any? do |line|
            token = line.split(" ", 2).first.to_s
            token == version.to_s || token.start_with?("#{version}-")
          end
        end

        def artifact_reachable?(gem_name, version, source:)
          response = get(URI("#{source.to_s.sub(%r{/+\z}, "")}/gems/#{gem_name}-#{version}.gem"), head: true)
          response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPRedirection)
        end

        def get(uri, head:)
          request = (head ? Net::HTTP::Head : Net::HTTP::Get).new(uri)
          # A stale proxy answer here would defeat the entire purpose.
          request["Cache-Control"] = "no-cache"
          request["Pragma"] = "no-cache"
          Net::HTTP.start(
            uri.host,
            uri.port,
            use_ssl: uri.scheme == "https",
            open_timeout: OPEN_TIMEOUT_SECONDS,
            read_timeout: READ_TIMEOUT_SECONDS
          ) { |http| http.request(request) }
        end
      end

      # One gem+version being waited on.
      Watch = Struct.new(:gem_name, :version, :started_at, :attempts, :next_at, :upstream_confirmed, :outcome, :reason) do
        def key
          "#{gem_name}-#{version}"
        end

        def resolved?
          !outcome.nil?
        end
      end

      # Polls any number of watches from one place, on one shared schedule.
      #
      # Outcomes: :ok (mirror serves it), :upstream_only (timed out, but the
      # push target serves it: the push is authoritative, mirror just lags),
      # :failed (neither registry serves it by the deadline).
      class Poller
        DEFAULT_TIMEOUT_SECONDS = 20 * 60
        DEFAULT_BASE_INTERVAL_SECONDS = 3
        DEFAULT_MAX_INTERVAL_SECONDS = 30

        attr_reader :source, :upstream, :timeout

        def initialize(source:, upstream:, timeout: DEFAULT_TIMEOUT_SECONDS, base_interval: DEFAULT_BASE_INTERVAL_SECONDS,
          max_interval: DEFAULT_MAX_INTERVAL_SECONDS, checker: Checker, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
          @source = source
          @upstream = upstream
          @timeout = timeout
          @base_interval = base_interval
          @max_interval = max_interval
          @checker = checker
          @clock = clock
          @watches = {}
        end

        def add(gem_name, version)
          key = "#{gem_name}-#{version}"
          @watches[key] ||= Watch.new(gem_name.to_s, version.to_s, now, 0, now, false, nil, nil)
        end

        def watch(gem_name, version)
          @watches["#{gem_name}-#{version}"]
        end

        def pending
          @watches.values.reject(&:resolved?)
        end

        def pending?
          !pending.empty?
        end

        # Seconds until the next watch is due (0 when one is due now), or nil
        # when nothing is pending.
        def seconds_until_due
          due = pending.map(&:next_at).min
          return nil unless due

          [due - now, 0].max
        end

        # Checks every due watch once. Returns the watches that resolved in
        # this pass.
        def poll_once
          resolved = []
          pending.each do |watch|
            next if watch.next_at > now

            watch.attempts += 1
            if @checker.visible?(watch.gem_name, watch.version, source: @source) == true
              watch.outcome = :ok
            else
              watch.upstream_confirmed ||= (@checker.published?(watch.gem_name, watch.version, source: @upstream) == true)
              if now - watch.started_at >= @timeout
                watch.outcome = watch.upstream_confirmed ? :upstream_only : :failed
              else
                watch.next_at = now + interval(watch.attempts)
              end
            end
            resolved << watch if watch.resolved?
          end
          resolved
        end

        # Grows 1.4x per attempt from the base, capped. A fast mirror passes on
        # attempt 1; a slow one is polled gently, not hammered.
        def interval(attempt)
          [(@base_interval * (1.4**(attempt - 1))).round, @max_interval].min
        end

        private

        def now
          @clock.call
        end
      end
    end
  end
end
