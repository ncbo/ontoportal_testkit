require "shellwords"

module Ontoportal
  module Testkit
    # The shared test base image, ontoportal/testkit-base:ruby<version>-<distro>,
    # built from docker/base/Dockerfile. Docker Hub is only a cache for it: a
    # tag that isn't published is built locally from the same Dockerfile.
    module BaseImage
      REPO = "ontoportal/testkit-base".freeze
      DEFAULT_DISTRO = "bookworm".freeze
      # Used when a component has no .ruby-version.
      DEFAULT_RUBY_VERSION = "3.4.13".freeze
      # A Ruby version that names an official ruby:<version>-<distro> image.
      RUBY_VERSION_PATTERN = /\A\d+\.\d+(?:\.\d+)?\z/
      TAG_PATTERN = /\A#{Regexp.escape(REPO)}:ruby(\d+\.\d+(?:\.\d+)?)-([a-z]+)\z/

      module_function

      def dockerfile_dir
        File.join(Ontoportal::Testkit.root, "docker", "base")
      end

      # "3.4.13" -> "ontoportal/testkit-base:ruby3.4.13-bookworm"; nil for a
      # version no official ruby image is tagged with (e.g. "jruby-9.4").
      def tag_for(ruby_version, distro: DEFAULT_DISTRO)
        return unless ruby_version.to_s.match?(RUBY_VERSION_PATTERN)

        "#{REPO}:ruby#{ruby_version}-#{distro}"
      end

      # {ruby_version:, distro:} for one of our own tags, nil for any other image.
      def parse(image)
        match = TAG_PATTERN.match(image.to_s)
        match && {ruby_version: match[1], distro: match[2]}
      end

      # `docker buildx build` for the base image. Without platforms it builds
      # for this machine and loads the result into the local image store, where
      # a component Dockerfile's FROM finds it.
      def build_command(ruby_version:, distro:, tag:, platforms: nil, push: false, java_package: nil)
        [
          "docker buildx build",
          ("--platform #{Shellwords.escape(platforms)}" if platforms),
          "-f #{Shellwords.escape(File.join(dockerfile_dir, "Dockerfile"))}",
          "--build-arg RUBY_VERSION=#{Shellwords.escape(ruby_version)}",
          "--build-arg DISTRO=#{Shellwords.escape(distro)}",
          ("--build-arg JAVA_PACKAGE=#{Shellwords.escape(java_package)}" if java_package && !java_package.strip.empty?),
          "-t #{Shellwords.escape(tag)}",
          (push ? "--push" : "--load"),
          Shellwords.escape(dockerfile_dir)
        ].compact.join(" ")
      end
    end
  end
end
