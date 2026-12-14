# frozen_string_literal: true

RSpec.describe "release_tag rake tasks" do # rubocop:disable RSpec/DescribeClass
  describe "rake kettle:release:tag_contract" do
    include_context "with rake", "release_tag" do
      let(:task_dir) { "lib/kettle/dev/rakelib" }
      let(:rakelib) { File.expand_path("../../../../lib/kettle/dev/rakelib", __dir__) }
    end

    let(:task_name) { "kettle:release:tag_contract" }
    let(:gemspec) { double("gemspec", name: "kettle-dev", version: Gem::Version.new("1.2.3")) }
    let(:helper) { double("gem_helper", base: "/tmp/root", gemspec: gemspec) }
    let(:gem_helper_class) { double("Bundler::GemHelperClass", instance: helper) }

    context "when Bundler::GemHelper is unavailable" do
      it "does nothing" do
        hide_const("Bundler::GemHelper")

        expect { invoke }.not_to raise_error
      end
    end

    context "when the tag does not exist or matches HEAD" do
      it "applies the bundler tag prefix and does not abort" do
        stub_const("Bundler::GemHelper", gem_helper_class)
        allow(Kettle::Dev::ReleaseTag).to receive(:bundler_prefix).with(root: "/tmp/root", gem_name: "kettle-dev").and_return("kettle-dev-")
        allow(Kettle::Dev::ReleaseTag).to receive(:mismatch_message).with("kettle-dev-v1.2.3", root: "/tmp/root").and_return(nil)
        expect(helper).to receive(:tag_prefix=).with("kettle-dev-")

        invoke
      end
    end

    context "when the tag exists on another commit" do
      it "aborts with the mismatch message" do
        stub_const("Bundler::GemHelper", gem_helper_class)
        allow(Kettle::Dev::ReleaseTag).to receive(:bundler_prefix).and_return("kettle-dev-")
        allow(helper).to receive(:tag_prefix=)
        allow(Kettle::Dev::ReleaseTag).to receive(:mismatch_message).and_return("tag exists on another commit")

        expect { invoke }.to raise_error(SystemExit)
      end
    end
  end

  describe "loading when Bundler's release:source_control_push task is defined" do
    include_context "with rake", "release_tag" do
      let(:task_dir) { "lib/kettle/dev/rakelib" }
      let(:rakelib) { File.expand_path("../../../../lib/kettle/dev/rakelib", __dir__) }
    end

    let(:task_name) { "kettle:release:tag_contract" }

    prepend_before do
      Rake.application = rake_app
      Rake::Task.define_task("release:source_control_push")
    end

    it "enhances release:source_control_push with the tag contract" do
      expect(Rake::Task["release:source_control_push"].prerequisites).to include("kettle:release:tag_contract")
    end
  end
end
