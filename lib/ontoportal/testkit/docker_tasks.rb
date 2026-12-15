require "fileutils"
require "open3"
require "rbconfig"
require "shellwords"
require_relative "component_config"

module Ontoportal
  module Testkit
    # Orchestrates docker compose based backend tests.
    #
    # - Backend names match compose profile names (ag, fs, vo, gd).
    # - Hostnames are NOT set for host Ruby runs; config defaults to localhost.
    # - Compose files are packaged under docker/compose/{base,backends,services,runtime}.
    class DockerTasks
      TESTKIT_ROOT = Ontoportal::Testkit.root
      COMPOSE_ROOT = File.join(TESTKIT_ROOT, "docker/compose")
      BASE_COMPOSE = File.join(COMPOSE_ROOT, "base.yml")
      BACKEND_OVERRIDE_DIR = File.join(COMPOSE_ROOT, "backends")
      SERVICE_OVERRIDE_DIR = File.join(COMPOSE_ROOT, "services")
      RUNTIME_OVERRIDE_DIR = File.join(COMPOSE_ROOT, "runtime")
      CONTAINER_NO_PORTS_OVERRIDE = File.join(RUNTIME_OVERRIDE_DIR, "no-ports.yml")
      # A test Dockerfile that takes its base image from the testkit.
      BASE_IMAGE_ARG = /^\s*ARG\s+TESTKIT_BASE_IMAGE\b/
      BUILDX_DOCKER_DRIVER_HOWTO = "switch to a buildx builder with the docker driver " \
        "(see `docker buildx ls`, e.g. `docker buildx use default`) or unset BUILDX_BUILDER".freeze
      # Values of OPTK_RUN_MODE, the same as the CI workflow's OPTK_CI_RUN_MODE;
      # the first is the default.
      RUN_MODES = %w[native container].freeze
      # Backend for `shell`, `shell:dev` and `up` when none is given; override
      # with OPTK_TEST_DOCKER_BACKEND. Not 4store: components are moving off it.
      DEFAULT_BACKEND = :vo

      BACKENDS = {
        ag: {
          label: "AllegroGraph",
          host_env: {
            "GOO_BACKEND_NAME" => "allegrograph",
            "GOO_PORT" => "10035",
            "GOO_PATH_QUERY" => "/repositories/ontoportal_test",
            "GOO_PATH_DATA" => "/repositories/ontoportal_test/statements",
            "GOO_PATH_UPDATE" => "/repositories/ontoportal_test/statements"
          }
        },
        fs: {
          label: "4store",
          host_env: {
            "GOO_BACKEND_NAME" => "4store",
            "GOO_PORT" => "9000",
            "GOO_PATH_QUERY" => "/sparql/",
            "GOO_PATH_DATA" => "/data/",
            "GOO_PATH_UPDATE" => "/update/"
          }
        },
        vo: {
          label: "Virtuoso",
          host_env: {
            "GOO_BACKEND_NAME" => "virtuoso",
            "GOO_PORT" => "8890",
            "GOO_PATH_QUERY" => "/sparql",
            "GOO_PATH_DATA" => "/sparql",
            "GOO_PATH_UPDATE" => "/sparql"
          }
        },
        gd: {
          label: "GraphDB",
          host_env: {
            "GOO_BACKEND_NAME" => "graphdb",
            "GOO_PORT" => "7200",
            "GOO_PATH_QUERY" => "/repositories/ontoportal_test",
            "GOO_PATH_DATA" => "/repositories/ontoportal_test/statements",
            "GOO_PATH_UPDATE" => "/repositories/ontoportal_test/statements"
          }
        }
      }.freeze

      def initialize
        @started_compose_scopes = {}
      end

      def backend_keys
        BACKENDS.keys
      end

      def backend_label(key)
        BACKENDS.fetch(key).fetch(:label)
      end

      def timeout
        (ENV["OPTK_TEST_DOCKER_TIMEOUT"] || "600").to_i
      end

      def default_backend
        raw = ENV["OPTK_TEST_DOCKER_BACKEND"].to_s.strip.downcase
        raw.empty? ? DEFAULT_BACKEND : raw.to_sym
      end

      def component_config
        @component_config ||= Ontoportal::Testkit::ComponentConfig.new
      end

      # What the bare `test:docker:<backend>` task runs: host Ruby by default
      # (`native`), or the `:container` task when OPTK_RUN_MODE=container. Lets
      # a developer opt into isolated, portless runs without retyping the
      # suffix; the explicit `:container` tasks ignore the variable.
      def run_backend(key)
        return run_host_backend(key) unless run_mode == "container"

        puts "OPTK_RUN_MODE=container: running test:docker:#{key} in a container"
        run_container_backend(key)
      end

      def run_mode
        raw = ENV["OPTK_RUN_MODE"].to_s.strip.downcase
        return RUN_MODES.first if raw.empty?
        return raw if RUN_MODES.include?(raw)

        abort_with("Unknown OPTK_RUN_MODE=#{raw.inspect}. Expected one of: #{RUN_MODES.join(", ")}")
      end

      def run_host_backend(key)
        ensure_testkit_initialized!
        with_backend_compose(key, container: false) { run_host_tests(key) }
        Rake::Task["test"].reenable
      end

      def run_container_backend(key)
        ensure_testkit_initialized!(container: true)
        ensure_base_image!
        with_backend_compose(key, container: true) { run_container_tests(key) }
      end

      def run_container_backend_dev(key)
        with_container_dev_mode { run_container_backend(key) }
      end

      def run_all_container_parallel(dev: false)
        # Once here, so the backend children find the image instead of each
        # pulling or building it at the same time.
        ensure_testkit_initialized!(container: true)
        ensure_base_image!
        suffix = dev ? "container:dev" : "container"
        run_backends_in_parallel(task_suffix: suffix)
      end

      def open_shell(backend: nil)
        ensure_testkit_initialized!(container: true)
        key = (backend || default_backend).to_sym
        # Reject a bad backend before ensure_base_image! spends minutes on a build.
        cfg!(key)
        ensure_base_image!
        files = compose_files_for(key, container: true)
        compose_scope = compose_scope_name(key: key, container: true)
        begin
          run_container_shell(key)
        ensure
          if compose_started?(compose_scope)
            compose_down(files: files, profiles: selected_profiles(key, container: true), compose_scope: compose_scope)
          end
        end
      end

      def open_shell_dev(backend: nil)
        with_container_dev_mode { open_shell(backend: backend) }
      end

      def up(backend: nil)
        key = (backend || default_backend).to_sym
        cfg!(key)
        compose_scope = compose_scope_name(key: key, container: false)
        compose_up(
          files: compose_files_for(key, container: false),
          profiles: selected_profiles(key, container: false),
          compose_scope: compose_scope
        )
      end

      def up_all
        compose_up(
          files: compose_files_for(nil, container: false),
          profiles: all_backend_profiles(container: false),
          compose_scope: compose_scope_name(key: :all, container: false)
        )
      end

      def down(backend: nil)
        if backend.nil?
          configured_backends.each { |key| down_backend(key) }
        elsif backend.to_s == "all"
          compose_down(
            files: compose_files_for(nil, container: false),
            profiles: all_backend_profiles(container: false),
            compose_scope: compose_scope_name(key: :all, container: false)
          )
        else
          key = backend.to_sym
          cfg!(key)
          down_backend(key)
        end
      end

      private

      def down_backend(key)
        compose_down(
          files: compose_files_for(key, container: false),
          profiles: selected_profiles(key, container: false),
          compose_scope: compose_scope_name(key: key, container: false)
        )
        compose_down(
          files: compose_files_for(key, container: true),
          profiles: selected_profiles(key, container: true),
          compose_scope: compose_scope_name(key: key, container: true)
        )
      end

      def abort_with(msg)
        warn(msg)
        exit(1)
      end

      def env_true?(name, default: false)
        raw = ENV.fetch(name, default ? "1" : "0").to_s.strip.downcase
        %w[1 true yes on].include?(raw)
      end

      def with_container_dev_mode
        prev = ENV["OPTK_TEST_DOCKER_CONTAINER_DEV_MODE"]
        ENV["OPTK_TEST_DOCKER_CONTAINER_DEV_MODE"] = "1"
        yield
      ensure
        if prev.nil?
          ENV.delete("OPTK_TEST_DOCKER_CONTAINER_DEV_MODE")
        else
          ENV["OPTK_TEST_DOCKER_CONTAINER_DEV_MODE"] = prev
        end
      end

      def shell!(cmd)
        puts "Running: #{cmd}"
        system(cmd) || abort_with("Command failed: #{cmd}")
      end

      def cfg!(key)
        cfg = BACKENDS[key]
        abort_with("Unknown backend key: #{key}. Supported: #{BACKENDS.keys.join(", ")}") unless cfg
        cfg
      end

      def compose_files(*files)
        files.flatten.map { |f| "-f #{f}" }.join(" ")
      end

      def profile_flags(profiles)
        Array(profiles).map { |profile| "--profile #{profile}" }.join(" ")
      end

      def compose_scope_name(key: nil, container: false)
        name = component_config.component_name.to_s.strip
        name = File.basename(Dir.pwd) if name.empty?

        scoped = [name, key&.to_s, (container ? "container" : nil)].compact.join("-")
        normalized = scoped.downcase.gsub(/[^a-z0-9_-]/, "-")
        normalized = "op-testkit" if normalized.empty?
        normalized
      end

      def compose_base(files, compose_scope:)
        # base.yml passes TESTKIT_BASE_IMAGE through only when it is set; an
        # empty value would reach `FROM` as a blank image name, so treat it as
        # unset and let the component Dockerfile default apply.
        ENV.delete("TESTKIT_BASE_IMAGE") if ENV["TESTKIT_BASE_IMAGE"]&.strip&.empty?
        component_dir = Shellwords.escape(Dir.pwd)
        testkit_root = Shellwords.escape(TESTKIT_ROOT)
        dockerfile = Shellwords.escape(component_config.dockerfile)
        target = Shellwords.escape(component_config.target)

        # Build args (see base.yml), each left unset when there is nothing to
        # pass, so the Dockerfile's own default applies: the base image picked
        # from .ruby-version, and .ruby-version itself as OPTK_RUBY_VERSION for
        # Dockerfiles that read it.
        image = base_image
        ruby_version = component_config.ruby_version
        build_env = [
          ("TESTKIT_BASE_IMAGE=#{Shellwords.escape(image)}" if image),
          ("OPTK_RUBY_VERSION=#{Shellwords.escape(ruby_version)}" if ruby_version)
        ].compact.map { |pair| " #{pair}" }.join

        "OPTK_TESTKIT_ROOT=#{testkit_root} OPTK_DOCKERFILE=#{dockerfile} OPTK_DOCKER_TARGET=#{target}#{build_env} docker compose --project-directory #{component_dir} -p #{compose_scope} #{compose_files(files)}"
      end

      # TESTKIT_BASE_IMAGE from the environment when set, else the config's
      # choice (`base_image:`, or the tag for the exact .ruby-version).
      def base_image
        env = ENV["TESTKIT_BASE_IMAGE"].to_s.strip
        env.empty? ? component_config.base_image : env
      end

      # Make the testkit base image available before compose builds FROM it:
      # use a local copy, else pull it, else build it from the gem's
      # docker/base/Dockerfile. Publishing to Docker Hub only saves that build.
      # Skipped for images that aren't ours (left to docker) and for a test
      # Dockerfile that doesn't take TESTKIT_BASE_IMAGE, which would never use it.
      def ensure_base_image!
        image = base_image
        spec = Ontoportal::Testkit::BaseImage.parse(image)
        return unless spec && dockerfile_uses_base_image?
        # Set below, so parallel backend children skip what the parent just did.
        return if ENV["OPTK_BASE_IMAGE_READY"] == image

        driver = buildx_driver
        reads_local_images = driver.nil? || driver == "docker"
        if system("docker", "image", "inspect", image, out: File::NULL, err: File::NULL)
          unless reads_local_images
            warn("WARNING: #{image} is local, but the active buildx builder (#{driver} driver) can't read local " \
              "images, so compose will pull it from Docker Hub instead. If that fails: #{BUILDX_DOCKER_DRIVER_HOWTO}.")
          end
        else
          puts "Base image #{image} is not local; pulling it"
          build_base_image!(image, spec, driver: driver, reads_local_images: reads_local_images) unless system("docker", "pull", image)
        end
        ENV["OPTK_BASE_IMAGE_READY"] = image
      end

      def build_base_image!(image, spec, driver:, reads_local_images:)
        # The image would land in the local store, where this builder can't see it.
        unless reads_local_images
          abort_with(
            "Could not pull #{image}, and the active buildx builder (#{driver} driver) can't use a locally built " \
            "image. #{BUILDX_DOCKER_DRIVER_HOWTO}, then run this again."
          )
        end

        puts "Could not pull #{image} (not published, or Docker Hub unreachable); building it locally"
        cmd = Ontoportal::Testkit::BaseImage.build_command(
          ruby_version: spec[:ruby_version], distro: spec[:distro], tag: image, java_package: ENV["OPTK_JAVA_PACKAGE"]
        )
        puts "Running: #{cmd}"
        return if system(cmd)

        abort_with(
          "Could not build #{image}. Check that Docker Hub is reachable and ruby:#{spec[:ruby_version]}-#{spec[:distro]} exists there, " \
          "or set `base_image:` in #{Ontoportal::Testkit::ComponentConfig::DEFAULT_PATH} (or TESTKIT_BASE_IMAGE)."
        )
      end

      # Driver of the buildx builder compose will build with (BUILDX_BUILDER or
      # `docker buildx use`). Only the docker driver reads the local image store;
      # docker-container and the others pull FROM images from the registry.
      # nil when it can't be determined.
      def buildx_driver
        output, status = Open3.capture2e("docker", "buildx", "inspect")
        status.success? ? output[/^Driver:\s*(\S+)/, 1] : nil
      rescue SystemCallError
        nil
      end

      # Whether the test Dockerfile takes its base from the TESTKIT_BASE_IMAGE build arg.
      def dockerfile_uses_base_image?
        dockerfile = component_config.dockerfile
        File.file?(dockerfile) && File.read(dockerfile).match?(BASE_IMAGE_ARG)
      end

      def required_scaffold_paths
        [
          Ontoportal::Testkit::ComponentConfig::DEFAULT_PATH,
          component_config.dockerfile
        ]
      end

      # container: also check how the test image picks its Ruby, which host
      # runs don't build.
      def ensure_testkit_initialized!(container: false)
        missing = required_scaffold_paths.reject { |path| File.exist?(path) }
        unless missing.empty?
          abort_with(
            "Missing testkit scaffold file(s): #{missing.join(", ")}. " \
            "Run `bundle exec rake test:testkit:init` in this component first."
          )
        end

        warn_ruby_drift(container: container)
      end

      # .ruby-version is the one place a component's Ruby is set; flag the
      # places that would quietly use another one. Warnings only, once per run.
      # The flag is an env var so parallel backend children, which inherit it,
      # don't repeat the parent's warnings.
      def warn_ruby_drift(container:)
        return if ENV["OPTK_RUBY_DRIFT_CHECKED"] == "1"

        ENV["OPTK_RUBY_DRIFT_CHECKED"] = "1"
        ruby_drift_warnings(container: container).each { |message| warn("WARNING: #{message}") }
      end

      def ruby_drift_warnings(container: true)
        version = component_config.ruby_version
        warnings = container ? test_image_ruby_warnings(version) : []
        warnings.concat(workflow_ruby_warnings(version)) if version
        warnings
      end

      # Cases where the container's Ruby isn't the one .ruby-version names.
      def test_image_ruby_warnings(version)
        config_path = Ontoportal::Testkit::ComponentConfig::DEFAULT_PATH
        dockerfile = component_config.dockerfile
        unless dockerfile_uses_base_image?
          return [] unless version && File.file?(dockerfile)

          return ["#{dockerfile} doesn't declare `ARG TESTKIT_BASE_IMAGE`, so the container's Ruby comes " \
            "from its own FROM, not .ruby-version (#{version})"]
        end
        # base_image: or TESTKIT_BASE_IMAGE names the image on purpose.
        return [] if component_config.explicit_base_image || !ENV["TESTKIT_BASE_IMAGE"].to_s.strip.empty?

        if version.nil?
          ["No .ruby-version, so the test image uses Ruby #{Ontoportal::Testkit::BaseImage::DEFAULT_RUBY_VERSION} " \
            "(#{base_image}); add a .ruby-version to choose the Ruby"]
        elsif base_image.nil?
          [".ruby-version #{version} doesn't name an official ruby image, so the test image keeps " \
            "its Dockerfile's default base; set `base_image:` in #{config_path}"]
        else
          []
        end
      end

      # Workflows that set their own Ruby instead of reading .ruby-version.
      def workflow_ruby_warnings(version)
        warnings = []
        Dir.glob(".github/workflows/*.{yml,yaml}").sort.each do |workflow|
          File.foreach(workflow).with_index(1) do |line, number|
            value = line[/^\s*ruby-version:\s*["']?([^"'\s#]+)/, 1]
            # Skip expressions and matrix lists; only a literal version is a second pin.
            next if value.nil? || value == ".ruby-version" || value.include?("${{") || value.start_with?("[", "{") || value == version

            warnings << "#{workflow}:#{number} sets ruby-version #{value}, but .ruby-version is #{version} " \
              "(use `ruby-version: .ruby-version`)"
          end
        end
        warnings
      end

      def backend_override_for(key)
        "#{BACKEND_OVERRIDE_DIR}/#{key}.yml"
      end

      def service_override_for(service_name)
        "#{SERVICE_OVERRIDE_DIR}/#{service_name}.yml"
      end

      def dependency_services
        env = ENV["OPTK_TEST_DOCKER_DEPENDENCY_SERVICES"]
        return env.split(",").map(&:strip).reject(&:empty?) if env && !env.strip.empty?

        component_config.dependency_services.map(&:to_s)
      end

      def dependency_override_files
        dependency_services.map do |service_name|
          override = service_override_for(service_name)
          abort_with("Missing dependency service override file: #{override}") unless File.exist?(override)
          override
        end
      end

      def compose_files_for(key = nil, container: false)
        files = [BASE_COMPOSE]
        files << backend_override_for(key) if container && key
        files.concat(dependency_override_files)
        files.concat(runtime_no_ports_overrides) if container
        files
      end

      def runtime_no_ports_overrides
        files = [CONTAINER_NO_PORTS_OVERRIDE]
        dependency_services.each do |service_name|
          override = File.join(RUNTIME_OVERRIDE_DIR, "no-ports-#{service_name}.yml")
          files << override if File.exist?(override)
        end
        files
      end

      def app_service
        component_config.app_service.to_s
      end

      def selected_profiles(key, container: false)
        profiles = [key.to_s]
        profiles << "container" if container
        profiles.concat(dependency_services)
        profiles.uniq
      end

      def all_backend_profiles(container: false)
        profiles = configured_backends.map(&:to_s)
        profiles << "container" if container
        profiles.concat(dependency_services)
        profiles.uniq
      end

      def configured_backends
        configured = component_config.backends.map { |b| b.to_s.strip.downcase.to_sym }.reject(&:empty?)
        configured = BACKENDS.keys if configured.empty?
        invalid = configured - BACKENDS.keys
        abort_with("Unknown backends in .ontoportal-testkit.yml: #{invalid.join(", ")}. Supported: #{BACKENDS.keys.join(", ")}") unless invalid.empty?
        configured
      end

      def compose_up(files:, profiles:, compose_scope:)
        ensure_testkit_initialized!
        shell!("#{compose_base(files, compose_scope: compose_scope)} #{profile_flags(profiles)} up -d --wait --wait-timeout #{timeout}")
        mark_compose_started!(compose_scope)
      end

      def compose_down(files:, compose_scope:, profiles: [])
        return puts("OPTK_KEEP_CONTAINERS=1 set, skipping docker compose down") if ENV["OPTK_KEEP_CONTAINERS"] == "1"

        cmd = [compose_base(files, compose_scope: compose_scope), profile_flags(profiles), "down"].reject(&:empty?).join(" ")
        shell!(cmd)
      end

      def mark_compose_started!(compose_scope)
        @started_compose_scopes[compose_scope] = true
      end

      def compose_started?(compose_scope)
        @started_compose_scopes[compose_scope] == true
      end

      def apply_host_env(key)
        cfg!(key)[:host_env].each { |k, v| ENV[k] = v }
      end

      def run_host_tests(key)
        apply_host_env(key)
        files = compose_files_for(key, container: false)
        profiles = selected_profiles(key, container: false)
        compose_scope = compose_scope_name(key: key, container: false)

        compose_up(files: files, profiles: profiles, compose_scope: compose_scope)
        with_default_testopts { Rake::Task["test"].invoke }
      end

      def run_container_tests(key)
        # Pre-create the host coverage dir so the bind mount in base.yml lands on
        # a user-owned dir instead of one docker creates as root.
        FileUtils.mkdir_p("coverage")
        with_container_stack(key) do |files:, profiles:, compose_scope:, run_flags:|
          shell!(
            "#{compose_base(files, compose_scope: compose_scope)} #{profile_flags(profiles)} " \
            "run --rm #{run_flags} #{app_service} bundle exec rake test #{container_test_rake_args}"
          )
        end
      end

      def container_test_rake_args
        args = []
        test = ENV["TEST"]

        args << "TEST=#{Shellwords.escape(test)}" if test && !test.strip.empty?
        args << "TESTOPTS=#{Shellwords.escape(effective_testopts)}"

        args.join(" ")
      end

      def effective_testopts
        raw = ENV["TESTOPTS"]
        return "--verbose" if raw.nil? || raw.strip.empty?

        raw
      end

      def with_default_testopts
        previous = ENV["TESTOPTS"]
        ENV["TESTOPTS"] = effective_testopts
        yield
      ensure
        if previous.nil?
          ENV.delete("TESTOPTS")
        else
          ENV["TESTOPTS"] = previous
        end
      end

      def run_container_shell(key)
        with_container_stack(key) do |files:, profiles:, compose_scope:, run_flags:|
          shell!(
            "#{compose_base(files, compose_scope: compose_scope)} #{profile_flags(profiles)} " \
            "run --rm #{run_flags} #{app_service} bash"
          )
        end
      end

      def with_container_stack(key)
        override = backend_override_for(key)
        abort_with("Missing compose override file: #{override}") unless File.exist?(override)
        abort_with("Missing compose override file: #{CONTAINER_NO_PORTS_OVERRIDE}") unless File.exist?(CONTAINER_NO_PORTS_OVERRIDE)

        files = compose_files_for(key, container: true)
        profiles = selected_profiles(key, container: true)
        compose_scope = compose_scope_name(key: key, container: true)
        # Bring up only dependency services; the test service itself is started via
        # `docker compose run` so we don't run duplicate test containers.
        up_profiles = profiles.reject { |profile| profile == "container" }
        compose_up(files: files, profiles: up_profiles, compose_scope: compose_scope)

        run_flags = container_run_flags(compose_scope: compose_scope)
        yield(files: files, profiles: profiles, compose_scope: compose_scope, run_flags: run_flags)
      end

      def container_run_flags(compose_scope:)
        flags = []
        flags << "--build" if container_build_enabled?
        flags.concat(container_mount_flags(compose_scope: compose_scope))
        flags.join(" ")
      end

      def container_build_enabled?
        return false if container_dev_mode?

        env_true?("OPTK_TEST_DOCKER_CONTAINER_BUILD", default: true)
      end

      def container_dev_mode?
        env_true?("OPTK_TEST_DOCKER_CONTAINER_DEV_MODE", default: false)
      end

      def container_mount_workdir_enabled?
        return true if container_dev_mode?

        env_true?("OPTK_TEST_DOCKER_CONTAINER_MOUNT_WORKDIR", default: false)
      end

      def container_bundle_volume_enabled?
        return true if container_dev_mode?

        env_true?("OPTK_TEST_DOCKER_CONTAINER_BUNDLE_VOLUME", default: false)
      end

      def container_mount_flags(compose_scope:)
        flags = []
        if container_mount_workdir_enabled?
          flags << "-v #{Shellwords.escape("#{Dir.pwd}:/app")}"
        end
        if container_bundle_volume_enabled?
          flags << "-v #{Shellwords.escape("#{compose_scope}-bundle:/usr/local/bundle")}"
        end
        flags
      end

      def with_backend_compose(key, container:)
        files = compose_files_for(key, container: container)
        compose_scope = compose_scope_name(key: key, container: container)
        yield(files, compose_scope)
      ensure
        if files && compose_scope && compose_started?(compose_scope)
          compose_down(files: files, profiles: selected_profiles(key, container: container), compose_scope: compose_scope)
        end
      end

      def run_backends_in_parallel(task_suffix:)
        backends = configured_backends.map(&:to_s)
        children = {}

        backends.each do |backend|
          cmd = [RbConfig.ruby, "-S", "bundle", "exec", "rake", "test:docker:#{backend}:#{task_suffix}"]
          puts "Starting [#{backend}]: #{cmd.join(" ")}"
          pid = spawn(*cmd, chdir: Dir.pwd, out: $stdout, err: $stderr)
          children[pid] = backend
        end

        failures = []
        children.each_key do |pid|
          _pid, status = Process.wait2(pid)
          backend = children[pid]
          if status.success?
            puts "Completed [#{backend}] successfully"
          else
            failures << backend
            puts "Failed [#{backend}] with exit status #{status.exitstatus}"
          end
        end

        abort_with("Parallel backend run failed: #{failures.join(", ")}") unless failures.empty?
      end
    end
  end
end
