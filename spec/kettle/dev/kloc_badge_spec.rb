# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"

RSpec.describe Kettle::Dev::KlocBadge do
  describe ".format_kloc" do
    it "formats positive line counts with three decimal places" do
      expect(described_class.format_kloc(76)).to eq("0.076")
      expect(described_class.format_kloc(2175)).to eq("2.175")
      expect(described_class.format_kloc(12_704)).to eq("12.704")
    end

    it "returns nil for zero, negative, or nil counts" do
      expect(described_class.format_kloc(0)).to be_nil
      expect(described_class.format_kloc(-10)).to be_nil
      expect(described_class.format_kloc(nil)).to be_nil
    end
  end

  describe ".kloc_from_changelog_section" do
    it "extracts KLOC from a positive COVERAGE denominator" do
      section = <<~MD
        ## [1.2.3] - 2026-11-28
        - COVERAGE: 97.70% -- 2125/2175 lines in 20 files
      MD

      expect(described_class.kloc_from_changelog_section(section)).to eq("2.175")
    end

    it "returns nil when the COVERAGE denominator is zero" do
      section = <<~MD
        ## [7.1.6] - 2026-08-31
        - COVERAGE: 0.00% -- 0/0 lines in 0 files
      MD

      expect(described_class.kloc_from_changelog_section(section)).to be_nil
    end

    it "returns nil when section is blank or has no COVERAGE line" do
      expect(described_class.kloc_from_changelog_section(nil)).to be_nil
      expect(described_class.kloc_from_changelog_section("## [1.0.0]\n")).to be_nil
    end
  end

  describe ".lines_from_coverage_json and .kloc_from_coverage_json" do
    it "counts relevant integer lines scoped to a member root without prefix collisions" do
      Dir.mktmpdir do |root|
        member = File.join(root, "gems", "ast-merge")
        sibling = File.join(root, "gems", "ast-merge-git")
        FileUtils.mkdir_p(File.join(member, "lib"))
        FileUtils.mkdir_p(File.join(sibling, "lib"))
        FileUtils.mkdir_p(File.join(root, "coverage"))

        coverage_path = File.join(root, "coverage", "coverage.json")
        payload = {
          "coverage" => {
            File.join(member, "lib", "a.rb") => {"lines" => [nil, 1, 0, nil, 3, "ignored"]},
            File.join(member, "lib", "b.rb") => {"lines" => [2, 0]},
            File.join(sibling, "lib", "c.rb") => {"lines" => [1, 1, 1, 1, 1]},
            "gems/ast-merge/lib/rel.rb" => {"lines" => [1, nil, 0]},
            File.join(member, "lib", "bad.rb") => "not-a-hash",
            File.join(member, "lib", "nolines.rb") => {"lines" => "not-an-array"}
          }
        }
        File.write(coverage_path, JSON.generate(payload))

        expect(described_class.lines_from_coverage_json(coverage_path, scope_root: member)).to eq(7)
        expect(described_class.kloc_from_coverage_json(coverage_path, scope_root: member)).to eq("0.007")
        expect(described_class.lines_from_coverage_json(coverage_path, scope_root: sibling)).to eq(5)
        expect(described_class.lines_from_coverage_json(coverage_path)).to eq(12)
      end
    end

    it "returns nil when coverage_path is missing, invalid JSON, or non-hash payload" do
      Dir.mktmpdir do |root|
        expect(described_class.lines_from_coverage_json(nil)).to be_nil
        expect(described_class.lines_from_coverage_json(File.join(root, "missing.json"))).to be_nil

        bad_json = File.join(root, "bad.json")
        File.write(bad_json, "{not json")
        expect(described_class.lines_from_coverage_json(bad_json)).to be_nil

        array_json = File.join(root, "array.json")
        File.write(array_json, "[]")
        expect(described_class.lines_from_coverage_json(array_json)).to be_nil

        no_cov_json = File.join(root, "no_cov.json")
        File.write(no_cov_json, JSON.generate({"coverage" => []}))
        expect(described_class.lines_from_coverage_json(no_cov_json)).to be_nil

        empty_cov_json = File.join(root, "empty.json")
        File.write(empty_cov_json, JSON.generate({"coverage" => {}}))
        expect(described_class.lines_from_coverage_json(empty_cov_json)).to eq(0)
        expect(described_class.kloc_from_coverage_json(empty_cov_json)).to be_nil
      end
    end
  end

  describe ".update_file, .update_project_readmes, and .update_from_coverage_json" do
    it "updates README.md and README.md.example from member-scoped coverage.json" do
      Dir.mktmpdir do |root|
        member = File.join(root, "gems", "prism-merge")
        other = File.join(root, "gems", "other-gem")
        FileUtils.mkdir_p(File.join(member, "lib"))
        FileUtils.mkdir_p(File.join(other, "lib"))
        FileUtils.mkdir_p(File.join(root, "coverage"))

        readme_path = File.join(member, "README.md")
        example_path = File.join(member, "README.md.example")
        badge = "[🧮kloc-img]: https://img.shields.io/badge/KLOC-0.000-FFDD67.svg?style=for-the-badge&logo=YouTube&logoColor=blue\n"
        File.write(readme_path, badge)
        File.write(example_path, badge)

        coverage_path = File.join(root, "coverage", "coverage.json")
        File.write(coverage_path, JSON.generate({
          "coverage" => {
            File.join(member, "lib", "prism.rb") => {"lines" => Array.new(4550, 1)},
            File.join(other, "lib", "other.rb") => {"lines" => Array.new(55_000, 1)}
          }
        }))

        updated = described_class.update_from_coverage_json(
          project_root: member,
          coverage_path: coverage_path
        )

        expect(updated).to eq([readme_path, example_path])
        expect(File.read(readme_path)).to include("KLOC-4.550-FFDD67.svg?style=for-the-badge&logo=YouTube&logoColor=blue")
        expect(File.read(example_path)).to include("KLOC-4.550-FFDD67.svg?style=for-the-badge&logo=YouTube&logoColor=blue")
      end
    end

    it "returns empty array and leaves README untouched when member has 0 lines in coverage.json" do
      Dir.mktmpdir do |root|
        member = File.join(root, "gems", "prism-merge")
        FileUtils.mkdir_p(member)
        FileUtils.mkdir_p(File.join(root, "coverage"))

        readme_path = File.join(member, "README.md")
        orig = "[🧮kloc-img]: https://img.shields.io/badge/KLOC-4.550-FFDD67.svg?style=flat\n"
        File.write(readme_path, orig)

        coverage_path = File.join(root, "coverage", "coverage.json")
        File.write(coverage_path, JSON.generate({"coverage" => {}}))

        expect(described_class.update_from_coverage_json(project_root: member, coverage_path: coverage_path)).to be_empty
        expect(File.read(readme_path)).to eq(orig)
        expect(described_class.update_project_readmes(member, nil)).to be_empty
        expect(described_class.update_file(readme_path, "")).to be(false)
      end
    end

    it "updates multiple monorepo members in a single parse via .update_members_from_coverage_json" do
      Dir.mktmpdir do |root|
        alpha = File.join(root, "gems", "alpha")
        beta = File.join(root, "gems", "beta")
        gamma = File.join(root, "gems", "gamma")
        [alpha, beta, gamma].each { |dir| FileUtils.mkdir_p(File.join(dir, "lib")) }
        FileUtils.mkdir_p(File.join(root, "coverage"))

        File.write(File.join(alpha, "README.md"), "[🧮kloc-img]: https://img.shields.io/badge/KLOC-0.000-FFDD67.svg?style=flat\n")
        File.write(File.join(beta, "README.md"), "[🧮kloc-img]: https://img.shields.io/badge/KLOC-5.053-FFDD67.svg?style=flat\n")
        File.write(File.join(gamma, "README.md"), "[🧮kloc-img]: https://img.shields.io/badge/KLOC-1.234-FFDD67.svg?style=flat\n")

        coverage_path = File.join(root, "coverage", "coverage.json")
        File.write(coverage_path, JSON.generate({
          "coverage" => {
            File.join(alpha, "lib", "a.rb") => {"lines" => Array.new(1250, 1)},
            File.join(beta, "lib", "b.rb") => {"lines" => Array.new(340, 0)}
          }
        }))

        updated = described_class.update_members_from_coverage_json(
          member_roots: [alpha, beta, gamma],
          coverage_path: coverage_path
        )

        expect(updated).to eq([File.join(alpha, "README.md"), File.join(beta, "README.md")])
        expect(File.read(File.join(alpha, "README.md"))).to include("KLOC-1.250-")
        expect(File.read(File.join(beta, "README.md"))).to include("KLOC-0.340-")
        expect(File.read(File.join(gamma, "README.md"))).to include("KLOC-1.234-")
        expect(described_class.update_members_from_coverage_json(member_roots: [alpha], coverage_path: File.join(root, "missing.json"))).to be_empty
      end
    end
  end
end
