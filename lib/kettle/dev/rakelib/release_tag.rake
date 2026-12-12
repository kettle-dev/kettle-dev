# frozen_string_literal: true

# Make Bundler's `rake release` create the tag the release tool expects
# (see Kettle::Dev::ReleaseTag) and refuse to reuse a tag on another commit.
namespace :kettle do
  namespace :release do
    desc "Apply the release tag contract to Bundler's rake release"
    task :tag_contract do
      next unless defined?(Bundler::GemHelper) && Bundler::GemHelper.instance

      helper = Bundler::GemHelper.instance
      root = helper.base
      prefix = Kettle::Dev::ReleaseTag.bundler_prefix(root: root, gem_name: helper.gemspec.name)
      helper.tag_prefix = prefix
      tag = "#{prefix}v#{helper.gemspec.version}"
      message = Kettle::Dev::ReleaseTag.mismatch_message(tag, root: root)
      abort(message) if message
    end
  end
end

if Rake::Task.task_defined?("release:source_control_push")
  Rake::Task["release:source_control_push"].enhance(["kettle:release:tag_contract"])
end
