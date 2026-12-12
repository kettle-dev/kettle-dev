# frozen_string_literal: true

require "tmpdir"
require "open3"

# Guarded so appraisals that omit gem_mine skip these specs instead of erroring.
begin
  require "gem_mine"
rescue LoadError
  nil
end

RSpec.describe "release tag contract" do # rubocop:disable RSpec/DescribeClass
  before do
    skip "gem_mine is not available" unless defined?(GemMine::Scaffold)
  end

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *args, chdir: dir)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out.strip
  end

  def commit_all(repo, message)
    git(repo, "add", ".")
    git(repo, "commit", "--no-verify", "-q", "-m", message)
  end

  def member_changelog
    <<~MD
      # Changelog

      ## [Unreleased]

      ## [8.0.3] - 2026-01-02
      - TAG: [kettle-jem-v8.0.3][8.0.3t]
      - member only

      [8.0.3]: https://github.com/o/r/compare/kettle-jem-v8.0.2...kettle-jem-v8.0.3
      [8.0.3t]: https://github.com/o/r/releases/tag/kettle-jem-v8.0.3
    MD
  end

  def root_changelog
    "# Root\n\n## [Unreleased]\n\n## [9.9.9] - 2026-01-01\n- root only\n"
  end

  # A real monorepo: a family gem at the git toplevel with its own CHANGELOG.md,
  # and an independently versioned member nested below it, scaffolded by GemMine.
  def with_monorepo
    Dir.mktmpdir("release-tag-contract-") do |repo|
      family = GemMine::Scaffold.new("family", root: repo, version: "9.9.9", files: {"CHANGELOG.md" => root_changelog})
      member = GemMine::Scaffold.new("kettle-jem", root: File.join(repo, "gems", "kettle-jem"), version: "8.0.3", files: {"CHANGELOG.md" => member_changelog})
      member.create
      family.create.initialize_git # commits the whole tree, member included
      yield repo, member.root
    end
  end

  def with_standalone_gem
    Dir.mktmpdir("release-tag-contract-") do |root|
      gem = GemMine::Scaffold.new("solo", root: root, version: "1.2.3").create.initialize_git
      yield gem.root
    end
  end

  let(:tag_module) { Kettle::Dev::ReleaseTag }

  it "keeps the plain v<version> tag for a standalone gem" do
    with_standalone_gem do |root|
      expect(tag_module.for_version("1.2.3", root: root, gem_name: "solo")).to eq("v1.2.3")
      expect(tag_module.bundler_prefix(root: root, gem_name: "solo")).to eq("")
    end
  end

  it "namespaces the tag for a nested monorepo member" do
    with_monorepo do |_repo, member|
      expect(tag_module.for_version("8.0.3", root: member, gem_name: "kettle-jem")).to eq("kettle-jem-v8.0.3")
      expect(tag_module.bundler_prefix(root: member, gem_name: "kettle-jem")).to eq("kettle-jem-")
      expect(tag_module.candidates("8.0.3", root: member, gem_name: "kettle-jem")).to eq(%w[kettle-jem-v8.0.3 v8.0.3 8.0.3])
    end
  end

  it "honors an explicit namespace override" do
    with_monorepo do |_repo, member|
      stub_env(tag_module::NAMESPACE_ENV => "none")
      expect(tag_module.for_version("8.0.3", root: member, gem_name: "kettle-jem")).to eq("v8.0.3")
      stub_env(tag_module::NAMESPACE_ENV => "custom")
      expect(tag_module.for_version("8.0.3", root: member, gem_name: "kettle-jem")).to eq("custom-v8.0.3")
    end
  end

  it "rejects an existing tag that points at a different commit" do
    with_monorepo do |repo, member|
      git(repo, "tag", "kettle-jem-v8.0.3")
      expect(tag_module.mismatch_message("kettle-jem-v8.0.3", root: member)).to be_nil
      File.write(File.join(member, "x.txt"), "x")
      commit_all(repo, "next")
      expect(tag_module.mismatch_message("kettle-jem-v8.0.3", root: member)).to include("refusing to release")
      expect(tag_module.mismatch_message("missing-tag", root: member)).to be_nil
    end
  end

  it "reads the gem name from any gemspec block variable" do
    pattern = tag_module::GEMSPEC_NAME_PATTERN
    expect("spec.name = \"a-b\"".match(pattern)[2]).to eq("a-b")
    expect("s.name    = 'c'".match(pattern)[2]).to eq("c")
  end

  it "detects the gem name of a GemMine-scaffolded (s.name) gemspec without aborting" do
    with_monorepo do |_repo, member|
      allow(Kettle::Dev::CIHelpers).to receive(:project_root).and_return(member)
      stub_env("K_CHANGELOG_GEM_NAME" => nil)
      expect(Kettle::Dev::ReleaseCLI.new.send(:detect_gem_name)).to eq("kettle-jem")
      expect(Kettle::Dev::ChangelogCLI.new(root: member).send(:detect_gem_name)).to eq("kettle-jem")
    end
  end

  it "treats git launch failures as no repository, no tag, and no HEAD" do
    allow(Open3).to receive(:capture2).and_raise(Errno::ENOENT)
    expect(tag_module.nested_in_repository?("/nowhere")).to be(false)
    expect(tag_module.commit_for("v1", root: "/nowhere")).to be_nil
    expect(tag_module.head_commit(root: "/nowhere")).to be_nil
  end

  describe "kettle:release:tag_contract rake task" do
    around do |example|
      require "rake"
      require "bundler/gem_helper"
      previous_app = Rake.application
      previous_helper = Bundler::GemHelper.instance
      begin
        Rake.application = Rake::Application.new
        example.run
      ensure
        Rake.application = previous_app
        Bundler::GemHelper.instance = previous_helper
      end
    end

    def load_release_tasks(member)
      Bundler::GemHelper.install_tasks(dir: member, name: "kettle-jem")
      load File.expand_path("../../../lib/kettle/dev/rakelib/release_tag.rake", __dir__)
    end

    it "runs before Bundler tags, so rake release creates the namespaced tag" do
      with_monorepo do |_repo, member|
        load_release_tasks(member)
        expect(Rake::Task["release:source_control_push"].prerequisites).to include("kettle:release:tag_contract")

        Rake::Task["kettle:release:tag_contract"].invoke
        expect(Bundler::GemHelper.instance.send(:version_tag)).to eq("kettle-jem-v8.0.3")
      end
    end

    it "aborts when the contract tag already points at another commit" do
      with_monorepo do |repo, member|
        load_release_tasks(member)
        git(repo, "tag", "kettle-jem-v8.0.3")
        File.write(File.join(member, "x.txt"), "x")
        commit_all(repo, "next")

        expect { Rake::Task["kettle:release:tag_contract"].invoke }.to raise_error(SystemExit)
      end
    end

    it "does nothing when Bundler's gem tasks are not installed" do
      with_monorepo do |_repo, member|
        load_release_tasks(member)
        Bundler::GemHelper.instance = nil
        expect { Rake::Task["kettle:release:tag_contract"].invoke }.not_to raise_error
      end
    end
  end

  describe "a nested member release" do
    def release_cli_for(member)
      allow(Kettle::Dev::CIHelpers).to receive(:project_root).and_return(member)
      Kettle::Dev::ReleaseCLI.new
    end

    it "tags locally, titles the GitHub release, and extracts the member changelog, not the root one" do
      with_monorepo do |_repo, member|
        stub_env("K_CHANGELOG_PATH" => nil, "K_CHANGELOG_GEM_NAME" => nil, "GITHUB_TOKEN" => "t")
        cli = release_cli_for(member)
        expect(cli.send(:release_tag_for, "8.0.3")).to eq("kettle-jem-v8.0.3")

        section, compare, tag_ref = cli.send(:extract_changelog_for_version, "8.0.3")
        expect(section).to include("member only")
        expect(section).not_to include("root only")
        expect(compare).to include("kettle-jem-v8.0.3")
        expect(tag_ref).to include("releases/tag/kettle-jem-v8.0.3")
        expect(cli.send(:extract_changelog_for_version, "9.9.9").first).to be_nil

        created = nil
        allow(cli).to receive_messages(preferred_github_remote: "origin", remote_url: "https://github.com/o/r.git")
        allow(cli).to receive(:github_create_release) { |**kw|
          created = kw
          [true, "ok"]
        }
        cli.send(:maybe_create_github_release!, "8.0.3")
        expect(created).to include(tag: "kettle-jem-v8.0.3", title: "kettle-jem-v8.0.3")
      end
    end

    it "verifies that the tag created by the gem release task matches the contract" do
      with_monorepo do |repo, member|
        cli = release_cli_for(member)
        expect { cli.send(:verify_release_tag!, "8.0.3") }.to raise_error(MockSystemExit, /expected tag kettle-jem-v8\.0\.3/)
        git(repo, "tag", "v8.0.3") # the shared family tag is not the member's tag
        expect { cli.send(:verify_release_tag!, "8.0.3") }.to raise_error(MockSystemExit, /expected tag kettle-jem-v8\.0\.3/)
        git(repo, "tag", "kettle-jem-v8.0.3")
        expect { cli.send(:verify_release_tag!, "8.0.3") }.not_to raise_error
      end
    end
  end
end
