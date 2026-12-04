# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Kettle::Dev::ReleaseCLI do
  describe "bundle check gate and install flock" do
    around do |example|
      Dir.mktmpdir("kettle-dev-bundle-gate") do |dir|
        @root = dir
        example.run
      end
    end

    before do
      allow(Kettle::Dev::CIHelpers).to receive(:project_root).and_return(@root)
      stub_env("KETTLE_DEV_BUNDLE_INSTALL_LOCK" => File.join(@root, "bundle-install.lock"))
    end

    let(:cli) { described_class.new }

    it "skips bundle install in materialize_release_lockfiles_for_release_tasks! when bundle check passes" do
      File.write(File.join(@root, "Gemfile"), "source \"https://rubygems.org\"\n")
      lockfile = File.join(@root, "Gemfile.lock")
      File.write(lockfile, "GEM\n  specs:\n")
      allow(cli).to receive_messages(release_lockfile_paths: [lockfile], bundle_satisfied?: true)
      allow(cli).to receive(:run_cmd!)

      cli.send(:materialize_release_lockfiles_for_release_tasks!)

      expect(cli).not_to have_received(:run_cmd!)
    end

    it "acquires the cross-process flock and runs bundle install when bundle check fails" do
      File.write(File.join(@root, "Gemfile"), "source \"https://rubygems.org\"\n")
      lockfile = File.join(@root, "Gemfile.lock")
      File.write(lockfile, "GEM\n  specs:\n")
      allow(cli).to receive_messages(release_lockfile_paths: [lockfile], bundle_satisfied?: false)
      allow(cli).to receive(:run_cmd!)

      cli.send(:materialize_release_lockfiles_for_release_tasks!)

      expect(cli).to have_received(:run_cmd!).with(include("bundle install")).once
      expect(File.exist?(File.join(@root, "bundle-install.lock"))).to be(true)
    end

    it "skips standard bin/setup when bundle is already satisfied, but runs custom bin/setup" do
      setup_path = File.join(@root, "bin", "setup")
      FileUtils.mkdir_p(File.dirname(setup_path))
      File.write(setup_path, "#!/usr/bin/env bash\nbundle \"${bundle_args[@]}\"\n# custom comment only\n")
      allow(cli).to receive(:bundle_satisfied?).and_return(true)
      allow(cli).to receive(:run_cmd!)

      cli.send(:run_release_setup!)
      expect(cli).not_to have_received(:run_cmd!)

      File.write(setup_path, "#!/usr/bin/env bash\nbundle \"${bundle_args[@]}\"\necho extra-setup\n")
      cli.send(:run_release_setup!)
      expect(cli).to have_received(:run_cmd!).with(include("bin/setup")).once
    end
  end
end
