# frozen_string_literal: true

RSpec.describe Kettle::Dev::ReleaseCLI do
  let(:cli) { described_class.new }

  before do
    allow(cli).to receive_messages(
      detect_gem_name: "example-gem",
      preferred_github_remote: "origin"
    )
    allow(cli).to receive(:remote_tag_exists?).with("origin", "v1.2.3").and_return(true)
    allow(cli).to receive(:extract_changelog_for_version).with("1.2.3").and_return(["## [1.2.3]", nil, nil])
    allow(Kettle::Dev::RubyGemsVersions).to receive(:fetch)
      .with("example-gem", version_hint: "1.2.3", refresh: true)
      .and_return([{"number" => "1.2.3"}])
    stub_env("GITHUB_TOKEN" => "token", "GH_TOKEN" => nil)
  end

  it "accepts a published version with a remote tag and changelog section" do
    result = cli.send(:github_release_backfill_check, "1.2.3")

    expect(result).to include(
      "ok" => true,
      "gem_name" => "example-gem",
      "tag" => "v1.2.3",
      "diagnostics" => []
    )
  end

  it "rejects a version that RubyGems.org does not publish" do
    allow(Kettle::Dev::RubyGemsVersions).to receive(:fetch).and_return([])

    result = cli.send(:github_release_backfill_check, "1.2.3")

    expect(result.fetch("ok")).to be(false)
    expect(result.fetch("diagnostics")).to include("RubyGems.org does not list example-gem 1.2.3")
  end

  it "rejects a missing remote tag rather than allowing GitHub to create one" do
    allow(cli).to receive(:remote_tag_exists?).with("origin", "v1.2.3").and_return(false)

    result = cli.send(:github_release_backfill_check, "1.2.3")

    expect(result.fetch("ok")).to be(false)
    expect(result.fetch("diagnostics")).to include('remote "origin" does not contain tag v1.2.3')
  end

  it "uses GH_TOKEN when GITHUB_TOKEN is absent" do
    stub_env("GITHUB_TOKEN" => nil, "GH_TOKEN" => "token")

    expect(cli.send(:github_release_token_configured?)).to be(true)
  end

  it "uses the configured family gem name without requiring a root gemspec" do
    stub_env("K_CHANGELOG_GEM_NAME" => "structuredmerge-ruby")
    allow(cli).to receive(:detect_gem_name).and_call_original

    expect(cli.send(:detect_gem_name)).to eq("structuredmerge-ruby")
  end

  it "uses the configured family changelog path for release notes" do
    Dir.mktmpdir("kettle-release-changelog") do |dir|
      path = File.join(dir, "CHANGELOG.md")
      File.write(path, "## [1.2.3]\n\n- Family release.\n")
      stub_env("K_CHANGELOG_PATH" => path)
      allow(cli).to receive(:extract_changelog_for_version).and_call_original

      section, compare_ref, tag_ref = cli.send(:extract_changelog_for_version, "1.2.3")

      expect(section).to include("Family release.")
      expect(compare_ref).to be_nil
      expect(tag_ref).to be_nil
    end
  end

  it "updates an existing release from its changelog section" do
    allow(cli).to receive(:remote_url).with("origin").and_return("git@github.com:acme/example-gem.git")
    allow(cli).to receive(:extract_changelog_for_version).with("1.2.3")
      .and_return(["## [1.2.3]\n\n- Release notes.\n", "[1.2.3]: compare\n", "[1.2.3t]: tag\n"])
    allow(cli).to receive(:github_update_release).and_return([true, "updated"])

    result = cli.send(:maybe_update_github_release!, "1.2.3")

    expect(result).to eq([true, "updated"])
    expect(cli).to have_received(:github_update_release).with(hash_including(
      owner: "acme",
      repo: "example-gem",
      token: "token",
      tag: "v1.2.3",
      title: "v1.2.3",
      body: a_string_including("## [1.2.3]\n\n- Release notes.\n\n[1.2.3]: compare\n[1.2.3t]: tag\n")
    ))
  end

  describe "maintenance-branch backfills" do
    def http_returning(response)
      http = instance_double(Net::HTTP)
      allow(http).to receive(:request).and_return(response)
      allow(Net::HTTP).to receive(:start).and_yield(http)
      allow(Kettle::Dev::CIHelpers).to receive(:github_rate_limit_wait!)
      http
    end

    def latest_response(tag)
      response = Net::HTTPOK.new("1.1", "200", "OK")
      allow(response).to receive(:body).and_return(JSON.dump("tag_name" => tag))
      response
    end

    it "does not mark an older version Latest" do
      http_returning(latest_response("v2.1.0"))

      expect(cli.send(:github_make_latest, owner: "o", repo: "r", token: "t", version: "1.4.11")).to eq("false")
    end

    it "marks the highest version Latest" do
      http_returning(latest_response("v2.1.0"))

      expect(cli.send(:github_make_latest, owner: "o", repo: "r", token: "t", version: "2.2.0")).to eq("true")
    end

    it "marks the first release Latest" do
      http_returning(Net::HTTPNotFound.new("1.1", "404", "Not Found"))

      expect(cli.send(:github_make_latest, owner: "o", repo: "r", token: "t", version: "1.0.0")).to eq("true")
    end

    it "sends target_commitish and make_latest when given" do
      http = http_returning(Net::HTTPCreated.new("1.1", "201", "Created"))

      ok, = cli.send(:github_create_release, owner: "o", repo: "r", token: "t", tag: "v1.4.11", title: "v1.4.11", body: "b", target: "1-4-stable", make_latest: "false")

      expect(ok).to be(true)
      expect(http).to have_received(:request).with(satisfy { |request|
        JSON.parse(request.body).values_at("target_commitish", "make_latest") == ["1-4-stable", "false"]
      })
    end

    it "omits target_commitish and make_latest when unknown" do
      http = http_returning(Net::HTTPCreated.new("1.1", "201", "Created"))

      cli.send(:github_create_release, owner: "o", repo: "r", token: "t", tag: "v1.0.0", title: "v1.0.0", body: "b")

      expect(http).to have_received(:request).with(satisfy { |request|
        !JSON.parse(request.body).key?("target_commitish") && !JSON.parse(request.body).key?("make_latest")
      })
    end

    it "reads release notes from CHANGELOG.md at the tag, not the checked-out branch" do
      Dir.mktmpdir("kettle-release-tag-changelog") do |root|
        git = ->(*args) { system("git", *args, chdir: root, out: File::NULL, err: File::NULL) || raise("git #{args.join(" ")} failed") }
        git.call("init", "-q")
        git.call("config", "user.email", "test@example.com")
        git.call("config", "user.name", "Test")
        git.call("config", "commit.gpgsign", "false")
        git.call("config", "tag.gpgSign", "false")
        File.write(File.join(root, "CHANGELOG.md"), "## [1.4.11]\n\n- Maintenance notes.\n")
        git.call("add", "CHANGELOG.md")
        git.call("commit", "-q", "-m", "release")
        git.call("tag", "v1.4.11")
        File.write(File.join(root, "CHANGELOG.md"), "## [2.0.0]\n\n- Main branch notes.\n")

        allow(Kettle::Dev::CIHelpers).to receive(:project_root).and_return(root)
        tag_cli = described_class.new
        allow(tag_cli).to receive(:extract_changelog_for_version).and_call_original
        stub_env("K_CHANGELOG_PATH" => nil)

        section, = tag_cli.send(:extract_changelog_for_version, "1.4.11")

        expect(section).to include("Maintenance notes.")
      end
    end

    it "reads a nested member changelog from the tag instead of the repository root changelog" do
      Dir.mktmpdir("kettle-release-member-changelog") do |root|
        git = ->(*args) { system("git", *args, chdir: root, out: File::NULL, err: File::NULL) || raise("git #{args.join(" ")} failed") }
        git.call("init", "-q")
        git.call("config", "user.email", "test@example.com")
        git.call("config", "user.name", "Test")
        git.call("config", "commit.gpgsign", "false")
        git.call("config", "tag.gpgSign", "false")
        member_root = File.join(root, "gems", "example")
        FileUtils.mkdir_p(member_root)
        File.write(File.join(root, "CHANGELOG.md"), "## [1.2.3]\n\n- Root notes.\n")
        File.write(File.join(member_root, "CHANGELOG.md"), "## [1.2.3]\n\n- Member notes.\n")
        git.call("add", ".")
        git.call("commit", "-q", "-m", "release")
        git.call("tag", "v1.2.3")
        File.write(File.join(member_root, "CHANGELOG.md"), "## [1.2.3]\n\n- Changed after tag.\n")

        allow(Kettle::Dev::CIHelpers).to receive(:project_root).and_return(member_root)
        stub_env("K_CHANGELOG_PATH" => File.join(member_root, "CHANGELOG.md"))
        section, = described_class.new.send(:extract_changelog_for_version, "1.2.3")

        expect(section).to include("Member notes.")
        expect(section).not_to include("Root notes.", "Changed after tag.")
      end
    end

    it "reads release notes from the member's own tag when a same-version shared tag predates the section" do
      # The structuredmerge-ruby 8.1.0 failure: the family's shared v<version>
      # tag is created at run start (before any member section exists), while
      # the member's real tag is <gem>-v<version>. The lookup must use the
      # same tag the release itself gets (release_tag_for), not "v<version>".
      Dir.mktmpdir("kettle-release-member-prefixed-tag") do |root|
        git = ->(*args) { system("git", *args, chdir: root, out: File::NULL, err: File::NULL) || raise("git #{args.join(" ")} failed") }
        git.call("init", "-q")
        git.call("config", "user.email", "test@example.com")
        git.call("config", "user.name", "Test")
        git.call("config", "commit.gpgsign", "false")
        git.call("config", "tag.gpgSign", "false")
        member_root = File.join(root, "gems", "example")
        FileUtils.mkdir_p(member_root)
        File.write(File.join(member_root, "example.gemspec"), "Gem::Specification.new { |spec| spec.name = \"example\" }\n")
        File.write(File.join(member_root, "CHANGELOG.md"), "## [1.2.2]\n\n- Older notes.\n")
        git.call("add", ".")
        git.call("commit", "-q", "-m", "family changelog commit")
        git.call("tag", "v1.2.3") # shared family tag, created before any member section
        File.write(File.join(member_root, "CHANGELOG.md"), "## [1.2.3]\n\n- Member notes.\n")
        git.call("add", ".")
        git.call("commit", "-q", "-m", "prepare member release")
        git.call("tag", "example-v1.2.3") # the member's own release tag
        File.write(File.join(member_root, "CHANGELOG.md"), "## [1.2.3]\n\n- Changed after tag.\n")

        allow(Kettle::Dev::CIHelpers).to receive(:project_root).and_return(member_root)
        stub_env("K_CHANGELOG_PATH" => File.join(member_root, "CHANGELOG.md"))
        section, = described_class.new.send(:extract_changelog_for_version, "1.2.3")

        expect(section).to include("Member notes.")
        expect(section).not_to include("Changed after tag.")
      end
    end

    it "passes the target branch through to the create request" do
      allow(cli).to receive_messages(
        remote_url: "git@github.com:acme/example-gem.git",
        github_make_latest: "false"
      )
      allow(cli).to receive(:extract_changelog_for_version).with("1.4.11").and_return(["## [1.4.11]\n", nil, nil])
      allow(cli).to receive(:github_create_release).and_return([true, "created"])

      cli.send(:maybe_create_github_release!, "1.4.11", target: "1-4-stable")

      expect(cli).to have_received(:github_create_release).with(hash_including(target: "1-4-stable", make_latest: "false"))
    end
  end
end
