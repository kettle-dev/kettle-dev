# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "open3"

RSpec.describe "release tag contract" do # rubocop:disable RSpec/DescribeClass
  def git(dir, *args)
    out, status = Open3.capture2e("git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *args, chdir: dir)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out.strip
  end

  # A monorepo with a root changelog and a nested, independently versioned member.
  def with_monorepo
    Dir.mktmpdir do |repo|
      member = File.join(repo, "gems", "kettle-jem")
      FileUtils.mkdir_p(member)
      File.write(File.join(repo, "CHANGELOG.md"), "# Root\n\n## [Unreleased]\n\n## [9.9.9] - 2026-01-01\n- root only\n")
      File.write(File.join(member, "kettle-jem.gemspec"), "Gem::Specification.new { |spec| spec.name = \"kettle-jem\" }\n")
      File.write(File.join(member, "CHANGELOG.md"), <<~MD)
        # Changelog

        ## [Unreleased]

        ## [8.0.3] - 2026-01-02
        - TAG: [kettle-jem-v8.0.3][8.0.3t]
        - member only

        [8.0.3]: https://github.com/o/r/compare/kettle-jem-v8.0.2...kettle-jem-v8.0.3
        [8.0.3t]: https://github.com/o/r/releases/tag/kettle-jem-v8.0.3
      MD
      git(repo, "init", "-q")
      git(repo, "add", ".")
      git(repo, "commit", "-q", "-m", "init")
      yield repo, member
    end
  end

  let(:tag_module) { Kettle::Dev::ReleaseTag }

  it "keeps the plain v<version> tag for a standalone gem" do
    Dir.mktmpdir do |root|
      git(root, "init", "-q")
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
      git(repo, "add", ".")
      git(repo, "commit", "-q", "-m", "next")
      expect(tag_module.mismatch_message("kettle-jem-v8.0.3", root: member)).to include("refusing to release")
      expect(tag_module.mismatch_message("missing-tag", root: member)).to be_nil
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
