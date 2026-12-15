require "fileutils"
require "erb"
require "tempfile"
require_relative "component_config"

module Ontoportal
  module Testkit
    # Scaffolds testkit files (component config, Dockerfile, rake loader, CI
    # workflow, Dependabot config) into a consumer repo. Helpers live here so they do not leak
    # onto the Object namespace in consumer processes.
    class InitTasks
      FORCE_VALUES = %w[1 true yes force].freeze
      # Written by a first init; later runs keep what the config says.
      DEFAULT_BACKENDS = %w[fs ag vo gd].freeze
      DEFAULT_DEPENDENCY_SERVICES = %w[mgrep].freeze

      def run(force_arg: nil)
        force = FORCE_VALUES.include?(force_arg.to_s.strip.downcase)
        # A create_only file belongs to the repo once it exists (under its path
        # or any of its `also_as` names), so init never diffs or overwrites it,
        # not even with force.
        kept = []
        targets = scaffold_targets.reject do |t|
          existing = t[:create_only] && [t[:path], *t[:also_as]].find { |path| File.exist?(path) }
          kept << existing if existing
          existing
        end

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
        puts "Kept (created only when missing, never overwritten): #{kept.join(", ")}" unless kept.empty?

        unless force
          puts "Use force overwrite (zsh-safe):"
          puts "  bundle exec rake 'test:testkit:init[force]'"
        end
      end

      private

      def scaffold_targets
        # Each setting: the init env var, else the existing config, else the
        # default, so re-running init doesn't reset a component's choices.
        component_name = init_setting("COMPONENT_NAME", "component_name", File.basename(Dir.pwd))
        app_service = init_setting("APP_SERVICE", "app_service", "test-container")
        dependency_services =
          if ENV.key?("DEPENDENCY_SERVICES")
            ENV["DEPENDENCY_SERVICES"].split(",")
          elsif existing_config.raw.key?("dependency_services")
            existing_config.dependency_services
          else
            DEFAULT_DEPENDENCY_SERVICES
          end
        dependency_services = string_list(dependency_services)
        backends = existing_config.raw.key?("backends") ? string_list(existing_config.backends) : DEFAULT_BACKENDS

        # Re-running init keeps writing to the configured path, so it never
        # overwrites a component's own ./Dockerfile
        dockerfile = init_setting("DOCKERFILE", "dockerfile", Ontoportal::Testkit::ComponentConfig::DEFAULT_DOCKERFILE)
        target = existing_config.target
        base_image = existing_config.explicit_base_image.to_s

        targets = [
          {
            path: Ontoportal::Testkit::ComponentConfig::DEFAULT_PATH,
            content: render_template(
              template_path(".ontoportal-testkit.yml.erb"),
              component_name: component_name,
              app_service: app_service,
              dockerfile: dockerfile,
              target: target,
              base_image: base_image,
              backends: backends,
              dependency_services: dependency_services
            )
          },
          {
            path: dockerfile,
            content: read_template(template_path("Dockerfile"))
          },
          {
            path: File.join("rakelib", "ontoportal_testkit.rake"),
            content: read_template(template_path("rakelib", "ontoportal_testkit.rake"))
          },
          {
            path: File.join(".github", "workflows", "testkit-unit-tests.yml"),
            content: read_template(template_path(".github", "workflows", "testkit-unit-tests.yml"))
          },
          {
            # Repo-wide: it may also hold other ecosystems or a target-branch.
            path: File.join(".github", "dependabot.yml"),
            content: read_template(template_path(".github", "dependabot.yml")),
            create_only: true,
            also_as: [File.join(".github", "dependabot.yaml")]
          }
        ]

        # A `target:` means the test image is a stage of the component's own
        # multi-stage Dockerfile; the thin template has no such stage, so leave
        # that file alone.
        targets.reject! { |t| t[:path] == dockerfile } unless target.empty?
        targets
      end

      # The init env var when set, else the existing config's value, else default.
      def init_setting(env_name, key, default)
        env = ENV[env_name].to_s.strip
        return env unless env.empty?

        existing = existing_config.raw[key].to_s.strip
        existing.empty? ? default : existing
      end

      def string_list(values)
        Array(values).map { |value| value.to_s.strip }.reject(&:empty?)
      end

      # The component's current config, so re-running init keeps its settings.
      # A config that no longer parses is ignored (and overwritten), so
      # `init[force]` can repair it.
      def existing_config
        @existing_config ||= Ontoportal::Testkit::ComponentConfig.new
      rescue ArgumentError => e
        warn("Ignoring #{Ontoportal::Testkit::ComponentConfig::DEFAULT_PATH}: #{e.message}")
        @existing_config = Ontoportal::Testkit::ComponentConfig.new(nil)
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
