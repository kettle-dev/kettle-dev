# frozen_string_literal: true

require "tmpdir"

RSpec.describe Kettle::Dev::DvcsCLI do
  include_context "with mocked git adapter"

  let(:argv) { ["--force", "my-org", "my-repo"] }

  it "normalizes remotes and writes .kettle/forges.yml when all fetches succeed" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
        # Also create a .git directory marker so some tools treat it as a repo-like folder
        Dir.mkdir(".git")

        # Prepare a stricter adapter double for this example to assert interactions
        adapter = instance_double(Kettle::Dev::GitAdapter)
        allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)

        # Clean working tree
        allow(adapter).to receive_messages(clean?: true, remotes: [], remotes_with_urls: {}, remote_url: nil)

        # Generic capture should succeed for all write commands
        allow(adapter).to receive(:capture).and_return(["", true])

        # Fetch from all three remotes should be attempted and succeed
        allow(adapter).to receive(:fetch).with("origin").and_return(true)
        allow(adapter).to receive(:fetch).with("gl").and_return(true)
        allow(adapter).to receive(:fetch).with("cb").and_return(true)

        status = described_class.new(argv).run!
        expect(status).to eq(0)

        state = Kettle::Dev.safe_load_yaml_file(".kettle/forges.yml")
        expect(state).to eq(
          "origin" => "github",
          "forges" => {"github" => "live", "gitlab" => "live", "codeberg" => "live"}
        )

        # verify some essential git remote operations were attempted
        # e.g., adding origin, gl, cb, and all remotes in some order
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "origin", "git@github.com:my-org/my-repo.git")).at_least(:once)
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "gl", "git@gitlab.com:my-org/my-repo.git")).at_least(:once)
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "cb", "git@codeberg.org:my-org/my-repo.git")).at_least(:once)
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "all", "git@github.com:my-org/my-repo.git")).at_least(:once)
      end
    end
  end

  it "marks failed forges pending and preserves manually opted-out forges", :check_output do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
        Dir.mkdir(".git")
        Dir.mkdir(".kettle")
        File.write(".kettle/forges.yml", <<~YAML)
          origin: github
          forges:
            github: live
            gitlab: live
            codeberg: off
        YAML

        adapter = instance_double(Kettle::Dev::GitAdapter)
        allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
        allow(adapter).to receive_messages(clean?: true, remotes: [], remotes_with_urls: {}, remote_url: nil)
        allow(adapter).to receive(:capture).and_return(["", true])

        # Fail GitLab and Codeberg
        allow(adapter).to receive(:fetch).with("origin").and_return(true)
        allow(adapter).to receive(:fetch).with("gl").and_return(false)
        allow(adapter).to receive(:fetch).with("cb").and_return(false)

        status = described_class.new(argv).run!
        expect(status).to eq(0)

        state = Kettle::Dev.safe_load_yaml_file(".kettle/forges.yml")
        expect(state.fetch("forges")).to eq("github" => "live", "gitlab" => "pending", "codeberg" => "off")
      end
    end
  end

  describe "--create" do
    def mock_create_adapter
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
      allow(adapter).to receive_messages(clean?: true, remotes: [], remotes_with_urls: {}, remote_url: nil)
      allow(adapter).to receive(:capture).and_return(["", true])
      allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/main"]).and_return(["", true])
      allow(adapter).to receive(:fetch).with("origin").and_return(true)
      adapter
    end

    it "creates a GitLab mirror via push-to-create and verifies it" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
          Dir.mkdir(".git")
          adapter = mock_create_adapter
          allow(adapter).to receive(:fetch).with("gl").and_return(false, true)
          allow(adapter).to receive(:fetch).with("cb").and_return(true)
          allow(adapter).to receive(:capture).with(["push", "gl", "main"])
            .and_return(["remote: The private project my-org/my-repo was created.", true])

          stub_env("GL_TOKEN" => nil, "GITLAB_TOKEN" => nil)
          status = described_class.new(["--force", "--create", "my-org", "my-repo"]).run!
          expect(status).to eq(0)

          state = Kettle::Dev.safe_load_yaml_file(".kettle/forges.yml")
          expect(state.fetch("forges").fetch("gitlab")).to eq("live")
          expect(adapter).to have_received(:capture).with(["push", "gl", "main"])
        end
      end
    end

    it "flips GitLab visibility via API when GL_TOKEN is set" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
          Dir.mkdir(".git")
          adapter = mock_create_adapter
          allow(adapter).to receive(:fetch).with("gl").and_return(false, true)
          allow(adapter).to receive(:fetch).with("cb").and_return(true)
          allow(adapter).to receive(:capture).with(["push", "gl", "main"])
            .and_return(["remote: The private project my-org/my-repo was created.", true])

          token_calls = []
          cli = described_class.new(["--force", "--create", "my-org", "my-repo"])
          allow(cli).to receive(:http_json_request) do |method, url, headers:, payload: nil|
            token_calls << [method, url, headers, payload]
            [200, {}]
          end

          stub_env("GL_TOKEN" => "secret", "GITLAB_TOKEN" => nil)
          expect(cli.run!).to eq(0)

          expect(token_calls).to eq([[:put, "https://gitlab.com/api/v4/projects/my-org%2Fmy-repo", {"PRIVATE-TOKEN" => "secret"}, {visibility: "public"}]])
        end
      end
    end

    it "refuses to treat a rename redirect as mirror creation" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
          Dir.mkdir(".git")
          adapter = mock_create_adapter
          allow(adapter).to receive(:fetch).with("gl").and_return(false)
          allow(adapter).to receive(:fetch).with("cb").and_return(true)
          allow(adapter).to receive(:capture).with(["push", "gl", "main"])
            .and_return(["remote: This push was redirected to the renamed project location", true])

          expect(described_class.new(["--force", "--create", "my-org", "my-repo"]).run!).to eq(0)

          state = Kettle::Dev.safe_load_yaml_file(".kettle/forges.yml")
          expect(state.fetch("forges").fetch("gitlab")).to eq("pending")
        end
      end
    end

    it "creates a Codeberg repo via the Forgejo API and pushes" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
          Dir.mkdir(".git")
          adapter = mock_create_adapter
          allow(adapter).to receive(:fetch).with("gl").and_return(true)
          allow(adapter).to receive(:fetch).with("cb").and_return(false, true)
          allow(adapter).to receive(:capture).with(["push", "cb", "main"]).and_return(["", true])

          api_calls = []
          cli = described_class.new(["--force", "--create", "my-org", "my-repo"])
          allow(cli).to receive(:http_json_request) do |method, url, headers:, payload: nil|
            api_calls << [method, url, payload]
            if method == :get
              [200, {"login" => "my-org"}]
            else
              [201, {}]
            end
          end

          stub_env("CB_TOKEN" => "secret", "CODEBERG_TOKEN" => nil)
          expect(cli.run!).to eq(0)

          expect(api_calls).to eq([
            [:get, "https://codeberg.org/api/v1/user", nil],
            [:post, "https://codeberg.org/api/v1/user/repos", {name: "my-repo", private: false}]
          ])
          expect(adapter).to have_received(:capture).with(["push", "cb", "main"])
          state = Kettle::Dev.safe_load_yaml_file(".kettle/forges.yml")
          expect(state.fetch("forges").fetch("codeberg")).to eq("live")
        end
      end
    end

    it "keeps Codeberg pending and prints guidance without a token", :check_output do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
          Dir.mkdir(".git")
          adapter = mock_create_adapter
          allow(adapter).to receive(:fetch).with("gl").and_return(true)
          allow(adapter).to receive(:fetch).with("cb").and_return(false)

          stub_env("CB_TOKEN" => nil, "CODEBERG_TOKEN" => nil)
          expect {
            expect(described_class.new(["--force", "--create", "my-org", "my-repo"]).run!).to eq(0)
          }.to output(/codeberg: push-to-create is disabled on Codeberg/).to_stdout_from_any_process

          state = Kettle::Dev.safe_load_yaml_file(".kettle/forges.yml")
          expect(state.fetch("forges").fetch("codeberg")).to eq("pending")
        end
      end
    end
  end

  it "uses default 'gh' as GitHub remote name when origin is gitlab" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
        File.write("README.md", "# Readme\n")
        Dir.mkdir(".git")
        adapter = instance_double(Kettle::Dev::GitAdapter)
        allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
        allow(adapter).to receive_messages(clean?: true, remotes: [], remotes_with_urls: {}, remote_url: nil)
        allow(adapter).to receive(:capture).and_return(["", true])
        allow(adapter).to receive(:fetch).with("origin").and_return(true)
        allow(adapter).to receive(:fetch).with("gh").and_return(true)
        allow(adapter).to receive(:fetch).with("cb").and_return(true)

        status = described_class.new(["--force", "--origin", "gitlab", "my-org", "my-repo"]).run!
        expect(status).to eq(0)

        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "origin", "git@gitlab.com:my-org/my-repo.git")).at_least(:once)
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "gh", "git@github.com:my-org/my-repo.git")).at_least(:once)
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "cb", "git@codeberg.org:my-org/my-repo.git")).at_least(:once)
      end
    end
  end

  it "honors --github-name override when origin is codeberg" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do # rubocop:disable ThreadSafety/DirChdir
        File.write("README.md", "# Readme\n")
        Dir.mkdir(".git")
        adapter = instance_double(Kettle::Dev::GitAdapter)
        allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
        allow(adapter).to receive_messages(clean?: true, remotes: [], remotes_with_urls: {}, remote_url: nil)
        allow(adapter).to receive(:capture).and_return(["", true])
        allow(adapter).to receive(:fetch).with("origin").and_return(true)
        allow(adapter).to receive(:fetch).with("gl").and_return(true)
        allow(adapter).to receive(:fetch).with("hub").and_return(true)

        status = described_class.new(["--force", "--origin", "codeberg", "--github-name", "hub", "my-org", "my-repo"]).run!
        expect(status).to eq(0)

        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "origin", "git@codeberg.org:my-org/my-repo.git")).at_least(:once)
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "gl", "git@gitlab.com:my-org/my-repo.git")).at_least(:once)
        expect(adapter).to have_received(:capture).with(array_including("remote", "add", "hub", "git@github.com:my-org/my-repo.git")).at_least(:once)
      end
    end
  end

  it "prints ahead/behind status for each remote relative to origin/main (with emoji for ahead > 0)" do
    Dir.mktmpdir do |_dir|
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)

      # Status mode should not require clean working tree, but clean? may be called in other flows
      allow(adapter).to receive(:clean?).and_return(true)

      # Simulate default origin=github and expected lookups
      allow(adapter).to receive_messages(
        remotes: ["origin", "gl", "cb"],
        remotes_with_urls: {"origin" => "git@github.com:org/repo.git"},
        remote_url: nil
      )

      # detect_default_branch!: first try origin/main ok
      allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/main"]).and_return(["", true])

      # fetches for status
      allow(adapter).to receive(:fetch).with("origin").and_return(true)
      allow(adapter).to receive(:fetch).with("gl").and_return(true)
      allow(adapter).to receive(:fetch).with("cb").and_return(true)

      # Show ahead/behind for gl and cb vs origin/main
      # Use output format "<left>\t<right>" or space – we split on whitespace
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...gl/main"]).and_return(["3\t1", true])
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...cb/main"]).and_return(["0\t0", true])
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "HEAD...origin/main"]).and_return(["", false])

      result = nil
      expect {
        result = described_class.new(["--force", "--status", "org", "repo"]).run!
      }.to output(/Remote status relative to origin\/main:.*- gitlab \(gl\): 🔴 ahead by 1, behind by 3.*- codeberg \(cb\): in sync/m).to_stdout_from_any_process
      expect(result).to eq(0)
    end
  end

  it "prefixes ✅️ when ahead by 0 and shows 🔴 when ahead > 0 (remote vs origin)", :check_output do
    adapter = instance_double(Kettle::Dev::GitAdapter)
    allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
    allow(adapter).to receive_messages(clean?: true, remotes: ["origin", "gl"], remotes_with_urls: {"origin" => "git@github.com:o/r.git"}, remote_url: nil)
    allow(adapter).to receive(:fetch).and_return(true)
    allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/main"]).and_return(["", true])
    # gl ahead 0, behind 2
    allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...gl/main"]).and_return(["2\t0", true])
    allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "HEAD...origin/main"]).and_return(["", false])
    expect {
      described_class.new(["--status", "o", "r"]).run!
    }.to output(/- gitlab \(gl\): ✅️ ahead by 0, behind by 2/).to_stdout_from_any_process
  end

  describe "detect_default_branch! variations" do
    it "falls back to master when origin/main missing but origin/master exists" do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
      allow(adapter).to receive_messages(clean?: true, remotes: ["origin"], remotes_with_urls: {"origin" => "git@github.com:o/r.git"}, remote_url: nil)
      allow(adapter).to receive(:fetch).and_return(true)
      # main fails, master ok
      allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/main"]).and_return(["", false])
      allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/master"]).and_return(["", true])
      # status rev-list returns empty to hit "no data" path for non-origin remotes
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/master...gl/master"]).and_return(["", false])
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/master...cb/master"]).and_return(["", false])
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "HEAD...origin/master"]).and_return(["", false])
      # Use status mode; provide inferred names
      # Names set so that github remote equals origin (so loop skips) and others nil
      # We'll simulate only github present as origin
      expect(
        described_class.new(["--status", "o", "r"]).run!
      ).to eq(0)
    end

    it "defaults to main when neither main nor master verifies" do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
      allow(adapter).to receive_messages(clean?: true, remotes: ["origin", "gl"], remotes_with_urls: {"origin" => "git@github.com:o/r.git"}, remote_url: nil)
      allow(adapter).to receive(:fetch).and_return(true)
      allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/main"]).and_return(["", false])
      allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/master"]).and_return(["", false])
      # Then show_status! should use origin/main as base; provide rev-list data
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...gl/main"]).and_return([" ", false])
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...cb/main"]).and_return([" ", false])
      allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "HEAD...origin/main"]).and_return(["", false])
      expect(
        described_class.new(["--status", "o", "r"]).run!
      ).to eq(0)
    end
  end

  it "prints no data when rev-list fails for a remote", :check_output do
    adapter = instance_double(Kettle::Dev::GitAdapter)
    allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
    allow(adapter).to receive_messages(clean?: true, remotes: ["origin", "gl"], remotes_with_urls: {"origin" => "git@github.com:o/r.git"}, remote_url: nil)
    allow(adapter).to receive(:fetch).and_return(true)
    allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/main"]).and_return(["", true])
    allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...gl/main"]).and_return(["", false])
    allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...cb/main"]).and_return(["", false])
    allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "HEAD...origin/main"]).and_return(["", false])
    expect {
      described_class.new(["--status", "o", "r"]).run!
    }.to output(/no data \(branch missing\?\)/).to_stdout_from_any_process
  end

  it "shows help and exits 0 on -h", :real_exit_adapter do
    cli = described_class.new(["-h"])
    expect { cli.send(:parse!) }.to raise_error(SystemExit) do |e|
      expect(e.status).to eq(0)
    end
  end

  it "aborts on invalid origin in opts bypassing OptionParser", :real_exit_adapter do
    cli = described_class.new([])
    cli.instance_variable_get(:@opts)[:origin] = "bitbucket"
    expect { cli.send(:parse!) }.to raise_error(SystemExit)
  end

  it "aborts when GitAdapter is missing", :real_exit_adapter do
    hide_const("Kettle::Dev::GitAdapter")
    cli = described_class.new([])
    expect { cli.send(:ensure_git_adapter!) }.to raise_error(SystemExit)
  end

  it "builds https forge urls when protocol is https" do
    cli = described_class.new(["--protocol", "https"])
    cli.send(:parse!)
    urls = cli.send(:forge_urls, "org", "repo")
    expect(urls[:github]).to eq("https://github.com/org/repo.git")
    expect(urls[:gitlab]).to eq("https://gitlab.com/org/repo.git")
    expect(urls[:codeberg]).to eq("https://codeberg.org/org/repo.git")
  end

  describe "resolve_org_repo" do
    it "infers org/repo from remote url when not provided" do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
      allow(adapter).to receive_messages(clean?: true, remotes: [], remotes_with_urls: {"upstream" => "git@github.com:orgx/repo-y.git"}, remote_url: nil, capture: ["", true], fetch: true)
      # Reach resolve_org_repo via status mode
      expect(described_class.new(["--status"]).send(:resolve_org_repo, adapter)).to eq(["orgx", "repo-y"])
    end

    it "aborts when force and cannot infer org/repo", :real_exit_adapter do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(adapter).to receive(:remotes_with_urls).and_return({})
      cli = described_class.new(["--force"])
      cli.send(:parse!)
      expect { cli.send(:resolve_org_repo, adapter) }.to raise_error(SystemExit)
    end

    it "prompts for org/repo when not force; respects defaults and required constraint" do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(adapter).to receive(:remotes_with_urls).and_return({})
      cli = described_class.new([])
      cli.send(:parse!)
      # Simulate user entering blank for org, then "myorg"; same for repo
      input = StringIO.new("\nmyorg\n\nmyrepo\n")
      $stdin = input
      begin
        begin
          cli.send(:prompt, "Organization name", default: nil)
        rescue
          nil
        end
        expect { cli.send(:prompt, "Repository name", default: nil) }.not_to raise_error
      ensure
        $stdin = STDIN
      end
    end
  end

  describe "ensure_remote_alignment! operations" do
    it "updates url when remote exists with different url" do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      cli = described_class.new([])
      allow(adapter).to receive(:remotes).and_return(["origin"])
      allow(adapter).to receive(:remote_url).with("origin").and_return("git@github.com:o/a.git")
      allow(adapter).to receive(:capture).with(["remote", "set-url", "origin", "git@github.com:o/r.git"]).and_return(["", true])
      cli.send(:ensure_remote_alignment!, adapter, "origin", "git@github.com:o/r.git")
      expect(adapter).to have_received(:capture).with(["remote", "set-url", "origin", "git@github.com:o/r.git"])
    end

    it "renames remote when url already present under different name" do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      cli = described_class.new([])
      allow(adapter).to receive(:remotes).and_return(["upstream"])
      allow(adapter).to receive_messages(remote_url: "git@github.com:o/r.git", remotes_with_urls: {"upstream" => "git@github.com:o/r.git"})
      allow(adapter).to receive(:capture).with(["remote", "rename", "upstream", "origin"]).and_return(["", true])
      cli.send(:ensure_remote_alignment!, adapter, "origin", "git@github.com:o/r.git")
      expect(adapter).to have_received(:capture).with(["remote", "rename", "upstream", "origin"])
    end
  end

  describe "configure_all_remote! variants" do
    it "removes existing all remote before recreating" do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      cli = described_class.new(["--force", "o", "r"])
      cli.send(:parse!)
      names = {origin: "origin", all: "all", github: "origin", gitlab: "gl", codeberg: "cb"}
      urls = {github: "git@github.com:o/r.git", gitlab: "git@gitlab.com:o/r.git", codeberg: "git@codeberg.org:o/r.git"}
      allow(adapter).to receive_messages(remotes: ["all"], capture: ["", true])
      cli.send(:configure_all_remote!, adapter, names, urls)
      expect(adapter).to have_received(:capture).with(["remote", "remove", "all"])
      expect(adapter).to have_received(:capture).with(["remote", "add", "all", "git@github.com:o/r.git"])
      expect(adapter).to have_received(:capture).with(["config", "--unset-all", "remote.all.fetch"])
      expect(adapter).to have_received(:capture).with(["config", "--add", "remote.all.fetch", "+refs/heads/*:refs/remotes/all/*"])
      expect(adapter).to have_received(:capture).with(["config", "--add", "remote.all.pushurl", "git@github.com:o/r.git"])
      expect(adapter).to have_received(:capture).with(["config", "--add", "remote.all.pushurl", "git@gitlab.com:o/r.git"])
      expect(adapter).to have_received(:capture).with(["config", "--add", "remote.all.pushurl", "git@codeberg.org:o/r.git"])
      cli.send(:configure_all_remote!, adapter, names, urls)
    end
  end

  describe "sh_git! error handling" do
    it "aborts when args contain empty value", :real_exit_adapter do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      cli = described_class.new([])
      expect { cli.send(:sh_git!, adapter, ["remote", "add", "", "x"]) }.to raise_error(SystemExit)
    end

    it "aborts when git.capture returns not ok", :real_exit_adapter do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(adapter).to receive(:capture).and_return(["boom", false])
      cli = described_class.new([])
      expect { cli.send(:sh_git!, adapter, ["remote", "add", "n", "x"]) }.to raise_error(SystemExit)
    end
  end

  describe "show_remotes! display" do
    it "prints remote -v output when available", :check_output do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(adapter).to receive(:capture).with(["remote", "-v"]).and_return(["origin\tgit@x (fetch)\n", true])
      cli = described_class.new([])
      expect { cli.send(:show_remotes!, adapter) }.to output(/Current remotes \(git remote -v\):/).to_stdout_from_any_process
    end

    it "falls back to listing mapping when remote -v not available", :check_output do
      adapter = instance_double(Kettle::Dev::GitAdapter)
      allow(adapter).to receive(:capture).with(["remote", "-v"]).and_return(["", false])
      allow(adapter).to receive(:remotes_with_urls).and_return({"a" => "url-a", "b" => "url-b"})
      cli = described_class.new([])
      expect { cli.send(:show_remotes!, adapter) }.to output(/Current remotes \(name => fetch URL\):\n  a\turl-a \(fetch\)\n  b\turl-b \(fetch\)/).to_stdout_from_any_process
    end
  end

  it "returns [0, {}] and warns when HTTP requests fail", :check_output do
    cli = described_class.new([])
    allow(Net::HTTP).to receive(:start).and_raise(StandardError.new("boom"))
    expect {
      expect(cli.send(:http_json_request, :get, "https://example.test/x", headers: {})).to eq([0, {}])
    }.to output(%r{HTTP GET https://example\.test/x failed}).to_stdout_from_any_process
  end

  it "abort! warns and exits 1", :check_output, :real_exit_adapter do
    cli = described_class.new([])
    expect { cli.send(:abort!, "nope") }.to raise_error(SystemExit) do |e|
      expect(e.status).to eq(1)
    end
  end

  it "shows local vs origin status section and emoji on ahead phrase", :check_output do
    adapter = instance_double(Kettle::Dev::GitAdapter)
    allow(Kettle::Dev::GitAdapter).to receive(:new).and_return(adapter)
    allow(adapter).to receive_messages(clean?: true, remotes: ["origin", "gl"], remotes_with_urls: {"origin" => "git@github.com:o/r.git"}, remote_url: nil)
    allow(adapter).to receive(:fetch).and_return(true)
    # detect_default_branch! ok on main
    allow(adapter).to receive(:capture).with(["rev-parse", "--verify", "origin/main"]).and_return(["", true])
    # remote gl status data (doesn't matter here)
    allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "origin/main...gl/main"]).and_return(["0\t0", true])
    # local vs origin: local ahead 2, behind 1
    allow(adapter).to receive(:capture).with(["rev-list", "--left-right", "--count", "HEAD...origin/main"]).and_return(["2\t1", true])

    expect {
      described_class.new(["--status", "o", "r"]).run!
    }.to output(/Local status relative to origin\/main:\n  - local \(HEAD\): 🔴 ahead by 2, behind by 1/).to_stdout_from_any_process
  end
end
