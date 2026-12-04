# frozen_string_literal: true

require "spec_helper"

RSpec.describe Kettle::Dev::CIMonitor do
  let(:recorded_events) { [] }
  let(:event_recorder) do
    events = recorded_events
    recorder = Object.new
    recorder.define_singleton_method(:emit) { |payload| events << payload }
    recorder
  end

  before do
    described_class.clear_warnings!
    allow(described_class).to receive(:sleep)
    allow(described_class).to receive(:puts)
    allow(described_class).to receive(:warn)
  end

  describe ".evaluate_time_limit_gate" do
    it "requires current.yml when present in the repo" do
      ok, detail = described_class.evaluate_time_limit_gate(
        workflows: %w[current.yml locked_deps.yml style.yml],
        passed: {"locked_deps.yml" => true, "style.yml" => true},
        failed: {}
      )
      expect(ok).to be(false)
      expect(detail).to include("current.yml did not pass")

      ok2, detail2 = described_class.evaluate_time_limit_gate(
        workflows: %w[current.yml locked_deps.yml style.yml],
        passed: {"current.yml" => true},
        failed: {}
      )
      expect(ok2).to be(true)
      expect(detail2).to eq("current.yml")
    end

    it "accepts any passing allow-listed test workflow when current.yml is absent" do
      ok, detail = described_class.evaluate_time_limit_gate(
        workflows: %w[rspec.yml style.yml],
        passed: {"rspec.yml" => true},
        failed: {}
      )
      expect(ok).to be(true)
      expect(detail).to eq("rspec.yml")
    end

    it "fails closed when no workflow matches the test-suite allow-list" do
      ok, detail = described_class.evaluate_time_limit_gate(
        workflows: %w[style.yml docs.yml],
        passed: {"style.yml" => true},
        failed: {}
      )
      expect(ok).to be(false)
      expect(detail).to include("fail-closed")
    end

    it "honors explicit required_workflows override" do
      ok, detail = described_class.evaluate_time_limit_gate(
        workflows: %w[custom_suite.yml style.yml],
        passed: {"custom_suite.yml" => true},
        failed: {},
        required_workflows: "custom_suite"
      )
      expect(ok).to be(true)
      expect(detail).to eq("custom_suite.yml")
    end

    it "never passes when any workflow failed" do
      ok, detail = described_class.evaluate_time_limit_gate(
        workflows: %w[current.yml style.yml],
        passed: {"current.yml" => true},
        failed: {"style.yml" => true}
      )
      expect(ok).to be(false)
      expect(detail).to include("failed")
    end
  end

  describe ".monitor_github_internal! with deadline" do
    before do
      allow(Kettle::Dev::CIHelpers).to receive_messages(
        ci_project_root: "/tmp/proj",
        current_branch: "main",
        current_head_sha: "a" * 40,
        run_jobs: []
      )
      allow(described_class).to receive_messages(
        preferred_github_remote: "origin",
        remote_url: "https://github.com/kettle-dev/demo.git",
        parse_github_owner_repo: %w[kettle-dev demo],
        preflight_github_ci!: %w[kettle-dev demo]
      )
    end

    it "proceeds with a warning and NDJSON event when current.yml passed and secondary workflow is still queued at the limit" do
      now = 100.0
      allow(described_class).to receive(:monotonic_time) do
        now += 350.0
      end
      allow(Kettle::Dev::CIHelpers).to receive(:latest_run) do |workflow_file:, **|
        if workflow_file == "current.yml"
          {"id" => 1, "status" => "completed", "conclusion" => "success", "html_url" => "https://github.com/kettle-dev/demo/actions/runs/1"}
        else
          {"id" => 2, "status" => "queued", "conclusion" => nil, "html_url" => "https://github.com/kettle-dev/demo/actions/runs/2"}
        end
      end

      result = described_class.monitor_github_internal!(
        restart_hint: "bundle exec kettle-release --start-step 10",
        workflows: %w[current.yml style.yml],
        event_recorder: event_recorder,
        deadline: 700.0,
        time_limit: 600.0
      )

      expect(result).to be(true)
      warnings = described_class.take_warnings
      expect(warnings.map { |w| w[:kind] }).to include("ci_time_limit_bypass")
      expect(warnings.first[:message]).to include("style.yml (queued)")
      expect(recorded_events.any? { |e| e[:action] == "github_time_limit" && e[:status] == "warning" }).to be(true)
    end

    it "aborts when the time limit is reached before current.yml passes" do
      now = 100.0
      allow(described_class).to receive(:monotonic_time) do
        now += 350.0
      end
      allow(Kettle::Dev::CIHelpers).to receive(:latest_run) do |workflow_file:, **|
        if workflow_file == "style.yml"
          {"id" => 1, "status" => "completed", "conclusion" => "success", "html_url" => "https://github.com/kettle-dev/demo/actions/runs/1"}
        else
          {"id" => 2, "status" => "in_progress", "conclusion" => nil, "html_url" => "https://github.com/kettle-dev/demo/actions/runs/2"}
        end
      end
      allow(described_class).to receive(:abort).and_raise(SystemExit.new(1))

      expect do
        described_class.monitor_github_internal!(
          restart_hint: "bundle exec kettle-release --start-step 10",
          workflows: %w[current.yml style.yml],
          event_recorder: event_recorder,
          deadline: 700.0,
          time_limit: 600.0
        )
      end.to raise_error(SystemExit)

      expect(recorded_events.any? { |e| e[:action] == "github_time_limit" && e[:status] == "failed" }).to be(true)
    end
  end
end
