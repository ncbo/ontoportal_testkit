require_relative "../lib/ontoportal/testkit"
require_relative "../lib/ontoportal/testkit/base_image"

namespace :test do
  namespace :testkit do
    namespace :docker do
      desc "Build the testkit base image (args: ruby_version,distro,tag,push; ruby_version defaults to .ruby-version; " \
           "without push=true it builds for this machine and loads it locally; env OPTK_JAVA_PACKAGE overrides the JRE package)"
      task :build_base, [:ruby_version, :distro, :tag, :push] do |_t, args|
        base_image = Ontoportal::Testkit::BaseImage
        # .ruby-version before ENV: chruby and the ruby images set RUBY_VERSION to
        # whichever Ruby is running, not the one the component pins.
        ruby_version = args[:ruby_version] || Ontoportal::Testkit::ComponentConfig.new(nil).ruby_version || ENV["RUBY_VERSION"]
        abort("Pass ruby_version (e.g. 3.4.13) or run from a directory with a .ruby-version") if ruby_version.to_s.empty?

        distro = args[:distro] || ENV["DISTRO"] || base_image::DEFAULT_DISTRO
        tag = args[:tag] || ENV["TESTKIT_BASE_TAG"] || base_image.tag_for(ruby_version, distro: distro)
        abort("No default tag for Ruby #{ruby_version}; pass tag") unless tag
        push = (args[:push] || ENV["TESTKIT_BASE_PUSH"] || "false") == "true"

        cmd = base_image.build_command(
          ruby_version: ruby_version,
          distro: distro,
          tag: tag,
          # Docker Hub gets both architectures; a local build only needs this one.
          platforms: (push ? "linux/amd64,linux/arm64/v8" : nil),
          push: push,
          java_package: ENV["OPTK_JAVA_PACKAGE"]
        )

        puts "Building base image: #{tag} (#{push ? "multi-arch, pushing" : "this machine, loading locally"})"
        puts "Running: #{cmd}"
        system(cmd) || abort("Command failed: #{cmd}")
      end
    end
  end
end
