# frozen_string_literal: true

require "fileutils"
require "json"

require_relative "registry_availability"

module Kettle
  module Dev
    # File-based channel between kettle-release children (clients) and ONE
    # central poll dispatcher (server) owned by the family process.
    #
    # Each release member is its own process, so a shared poller needs IPC.
    # A directory of small files is enough and needs no sockets or ports:
    #
    #   <dir>/<gem>-<version>.req   child -> dispatcher: please watch this
    #   <dir>/<gem>-<version>.ack   dispatcher -> child: claimed, will answer
    #   <dir>/<gem>-<version>.res   dispatcher -> child: final outcome (JSON)
    #
    # The child only ever sleeps and stats one local file. All registry traffic
    # comes from the dispatcher's single schedule. If no dispatcher answers
    # (standalone `kettle-release`, dispatcher died) the client returns nil and
    # the caller polls locally, so the channel is strictly an optimization.
    module ProbeDispatch
      ENV_DIR = "KETTLE_RELEASE_PROBE_DISPATCH_DIR"
      ACK_TIMEOUT_SECONDS = 10
      RESULT_GRACE_SECONDS = 60
      TICK_SECONDS = 0.25

      module_function

      def dir_from_env(env = ENV)
        value = env.fetch(ENV_DIR, "").to_s
        value.empty? ? nil : value
      end

      def path(dir, key, ext)
        File.join(dir, "#{key.to_s.gsub(/[^A-Za-z0-9_.-]+/, "_")}.#{ext}")
      end

      def write_atomic(file, payload)
        tmp = "#{file}.#{$$}.tmp"
        File.write(tmp, JSON.generate(payload))
        File.rename(tmp, file)
      end

      # Client side. Returns {"outcome" => "ok"|"upstream_only"|"failed", ...}
      # or nil when no dispatcher is serving (caller must poll locally).
      module Client
        module_function

        def await(dir:, gem_name:, version:, result_timeout:, sleeper: Kernel.method(:sleep), clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
          key = "#{gem_name}-#{version}"
          req = ProbeDispatch.path(dir, key, "req")
          ack = ProbeDispatch.path(dir, key, "ack")
          res = ProbeDispatch.path(dir, key, "res")
          FileUtils.mkdir_p(dir)
          [ack, res].each { |stale| FileUtils.rm_f(stale) }
          ProbeDispatch.write_atomic(req, {"gem" => gem_name.to_s, "version" => version.to_s, "pid" => $$})

          started = clock.call
          until File.exist?(ack) || File.exist?(res)
            if clock.call - started > ACK_TIMEOUT_SECONDS
              FileUtils.rm_f(req)
              return nil
            end
            sleeper.call(TICK_SECONDS)
          end

          deadline = clock.call + result_timeout + RESULT_GRACE_SECONDS
          until File.exist?(res)
            return nil if clock.call > deadline

            sleeper.call(TICK_SECONDS)
          end
          JSON.parse(File.read(res))
        rescue JSON::ParserError, SystemCallError
          nil
        end
      end

      # Server side: one thread, one Poller, every member's watch.
      class Server
        attr_reader :poller

        def initialize(dir:, poller:, tick: TICK_SECONDS)
          @dir = dir
          @poller = poller
          @tick = tick
          @mutex = Mutex.new
          @stop = false
          @thread = nil
        end

        def start
          FileUtils.mkdir_p(@dir)
          @thread = Thread.new { run } # rubocop:disable ThreadSafety/NewThread -- the single central poll dispatcher.
          self
        end

        def stop
          @mutex.synchronize { @stop = true }
          @thread&.join(5)
          @thread = nil
        end

        # One scan + one poll pass. Public so it can be driven synchronously.
        def tick
          claim_requests
          @poller.poll_once.each { |watch| answer(watch) }
        end

        private

        def run
          until @mutex.synchronize { @stop }
            tick
            sleep(@tick)
          end
        rescue => error
          warn("[kettle-family] probe dispatcher stopped: #{error.class}: #{error.message}")
        end

        def claim_requests
          Dir.glob(File.join(@dir, "*.req")).sort.each do |req|
            begin
              data = JSON.parse(File.read(req))
              FileUtils.rm_f(req)
              watch = @poller.add(data.fetch("gem"), data.fetch("version"))
              ProbeDispatch.write_atomic(ProbeDispatch.path(@dir, watch.key, "ack"), {"claimed" => true})
            rescue JSON::ParserError, KeyError, SystemCallError
              FileUtils.rm_f(req)
            end
          end
        end

        def answer(watch)
          ProbeDispatch.write_atomic(
            ProbeDispatch.path(@dir, watch.key, "res"),
            {"outcome" => watch.outcome.to_s, "attempts" => watch.attempts, "upstream_confirmed" => watch.upstream_confirmed}
          )
        end
      end
    end
  end
end
