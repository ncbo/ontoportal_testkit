require "yaml"
require_relative "base_image"

module Ontoportal
  module Testkit
    class ComponentConfig
      DEFAULT_PATH = ".ontoportal-testkit.yml".freeze
      DEFAULT_DOCKERFILE = "Dockerfile".freeze
      # Empty builds the Dockerfile's last stage, as plain `docker build` does
      DEFAULT_TARGET = "".freeze
      RUBY_VERSION_FILE = ".ruby-version".freeze

      attr_reader :path, :raw

      # A nil path gives an empty config (every key at its default).
      def initialize(path = DEFAULT_PATH)
        @path = path
        @raw = (path && File.exist?(path)) ? load_yaml(path) : {}
      end

      def component_name
        raw.fetch("component_name", File.basename(Dir.pwd))
      end

      def app_service
        raw.fetch("app_service", "test-container")
      end

      # Relative to the component root (the build context).
      def dockerfile
        string_setting("dockerfile") || DEFAULT_DOCKERFILE
      end

      def target
        string_setting("target") || DEFAULT_TARGET
      end

      # The image the test Dockerfile builds FROM (passed as TESTKIT_BASE_IMAGE):
      # `base_image:` when set, else the testkit base image for the component's
      # exact .ruby-version (BaseImage::DEFAULT_RUBY_VERSION without one). nil,
      # for a version no official ruby image has, leaves the Dockerfile's own
      # default in charge.
      def base_image
        explicit_base_image || BaseImage.tag_for(ruby_version || BaseImage::DEFAULT_RUBY_VERSION)
      end

      # `base_image:` as written in the config; nil when it isn't set.
      def explicit_base_image
        string_setting("base_image")
      end

      def backends
        Array(raw.fetch("backends", %w[fs ag vo gd]))
      end

      def dependency_services
        Array(raw.fetch("dependency_services", []))
      end

      # The component's pinned Ruby (e.g. "3.4.12", from "3.4.12" or
      # "ruby-3.4.12"); nil without a non-empty .ruby-version
      def ruby_version
        return unless File.exist?(RUBY_VERSION_FILE)

        version = File.read(RUBY_VERSION_FILE).strip.delete_prefix("ruby-")
        version.empty? ? nil : version
      end

      private

      # A key left blank (`dockerfile:`) reads as unset, not as "" or nil.
      def string_setting(key)
        value = raw[key].to_s.strip
        value.empty? ? nil : value
      end

      def load_yaml(path)
        content = File.read(path)
        parsed = YAML.safe_load(content, permitted_classes: [], permitted_symbols: [], aliases: false)
        parsed.is_a?(Hash) ? parsed : {}
      rescue Psych::Exception => e
        raise ArgumentError, "Invalid YAML in #{path}: #{e.message}"
      end
    end
  end
end
