require "fileutils"
require "erb"
require "tempfile"
require_relative "component_config"

module Ontoportal
  module Testkit
    # Scaffolds testkit files (component config, Dockerfile, rake loader, CI
    # workflow) into a consumer repo. Helpers live here so they do not leak
    # onto the Object namespace in consumer processes.
    class InitTasks
      FORCE_VALUES = %w[1 true yes force].freeze

      # Base image line used when the component has no `.ruby-version`.
      DEFAULT_RUBY_VERSION = "3.4"
      DEFAULT_DISTRO = "bookworm"
      # Ruby lines published on a distro other than DEFAULT_DISTRO
      # (ontoportal/testkit-base:ruby<version>-<distro>).
      LEGACY_DISTROS = {"3.2" => "bullseye"}.freeze

      def run(force_arg: nil)
        force = FORCE_VALUES.include?(force_arg.to_s.strip.downcase)
        targets = scaffold_targets

        print_all_content_diffs(targets) unless force

        written = []
        skipped = []
        unchanged = []

        targets.each do |target|
          path = target[:path]
          content = target[:content]

          if File.exist?(path) && File.read(path) == content
            unchanged << path
            next
          end

          should_write = force || !File.exist?(path) || confirm_overwrite(path)
          if should_write
            dir = File.dirname(path)
            FileUtils.mkdir_p(dir) unless dir == "."
            File.write(path, content)
            written << path
          else
            skipped << path
          end
        end

        puts "Written: #{written.join(", ")}" unless written.empty?
        puts "Unchanged: #{unchanged.join(", ")}" unless unchanged.empty?
        puts "Skipped (already exists): #{skipped.join(", ")}" unless skipped.empty?

        unless force
          puts "Use force overwrite (zsh-safe):"
          puts "  bundle exec rake 'test:testkit:init[force]'"
        end
      end

      private

      def scaffold_targets
        component_name = (ENV["COMPONENT_NAME"] || File.basename(Dir.pwd)).to_s.strip
        app_service = (ENV["APP_SERVICE"] || "test-container").to_s.strip
        dependency_services = ENV.fetch("DEPENDENCY_SERVICES", "mgrep")
          .split(",")
          .map(&:strip)
          .reject(&:empty?)

        # Re-running init keeps writing to the configured path, so it never
        # overwrites a component's own ./Dockerfile
        env_dockerfile = ENV["DOCKERFILE"].to_s.strip
        dockerfile = env_dockerfile.empty? ? existing_config.dockerfile : env_dockerfile
        target = existing_config.target

        targets = [
          {
            path: Ontoportal::Testkit::ComponentConfig::DEFAULT_PATH,
            content: render_template(
              template_path(".ontoportal-testkit.yml.erb"),
              component_name: component_name,
              app_service: app_service,
              dockerfile: dockerfile,
              target: target,
              dependency_services: dependency_services
            )
          },
          {
            path: dockerfile,
            content: render_template(template_path("Dockerfile.erb"), **base_image_line)
          },
          {
            path: File.join("rakelib", "ontoportal_testkit.rake"),
            content: read_template(template_path("rakelib", "ontoportal_testkit.rake"))
          },
          {
            path: File.join(".github", "workflows", "testkit-unit-tests.yml"),
            content: read_template(template_path(".github", "workflows", "testkit-unit-tests.yml"))
          }
        ]

        # A `target:` means the test image is a stage of the component's own
        # multi-stage Dockerfile; the thin template has no such stage, so leave
        # that file alone.
        targets.reject! { |t| t[:path] == dockerfile } unless target.empty?
        targets
      end

      # The component's current config, so re-running init keeps its
      # `dockerfile:` and `target:`. A config that no longer parses is ignored
      # (and overwritten), so `init[force]` can repair it.
      def existing_config
        @existing_config ||= Ontoportal::Testkit::ComponentConfig.new
      rescue ArgumentError => e
        warn("Ignoring #{Ontoportal::Testkit::ComponentConfig::DEFAULT_PATH}: #{e.message}")
        @existing_config = Ontoportal::Testkit::ComponentConfig.new(nil)
      end

      # Match the scaffolded Dockerfile to the component's `.ruby-version`
      # (major.minor), so container runs use the same Ruby line as host runs.
      def base_image_line
        full = existing_config.ruby_version.to_s
        ruby_version = full[/\A(\d+\.\d+)/, 1] || DEFAULT_RUBY_VERSION
        {ruby_version: ruby_version, distro: LEGACY_DISTROS.fetch(ruby_version, DEFAULT_DISTRO)}
      end

      def template_path(*parts)
        File.join(Ontoportal::Testkit.root, "templates", "init", *parts)
      end

      def confirm_overwrite(path)
        $stdout.print("`#{path}` exists. Overwrite? [y/N]: ")
        answer = $stdin.gets
        return false if answer.nil?

        %w[y yes].include?(answer.strip.downcase)
      end

      def print_all_content_diffs(targets)
        targets.each do |target|
          path = target[:path]
          next unless File.exist?(path)

          print_content_diff(path, target[:content])
        end
      end

      def print_content_diff(path, new_content)
        current_content = File.read(path)
        return if current_content == new_content

        Tempfile.create(["existing-", File.extname(path)]) do |existing|
          Tempfile.create(["generated-", File.extname(path)]) do |generated|
            existing.write(current_content)
            existing.flush
            generated.write(new_content)
            generated.flush

            puts "\nDiff for #{path}:"
            system("diff", "-u",
              "--label", "existing/#{path}", existing.path,
              "--label", "generated/#{path}", generated.path)
            puts
          end
        end
      end

      def read_template(path)
        abort("Missing init template: #{path}") unless File.exist?(path)
        File.read(path)
      end

      def render_template(path, vars = {})
        ERB.new(read_template(path), trim_mode: "-").result_with_hash(vars)
      end
    end
  end
end
