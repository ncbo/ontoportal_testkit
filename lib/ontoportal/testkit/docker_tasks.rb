require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "shellwords"
require "socket"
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

      # Host ports the given stack selection would publish, sorted and deduped.
      #
      # Public so the maintainer-only compose contract check exercises the same
      # derivation the port preflight uses, rather than a parallel
      # reimplementation that could drift from it.
      def published_ports_for(key: nil, container: false, all_backends: false)
        profiles = if all_backends
          all_backend_profiles(container: container)
        else
          selected_profiles(key, container: container)
        end

        # `config` resolves files without touching the daemon, so the project
        # name is irrelevant here — nothing is created under it.
        configured_port_bindings(
          files: compose_files_for(key, container: container),
          profiles: profiles,
          compose_scope: "optk-probe"
        ).map { |binding| binding[:port] }.uniq.sort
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

      # [stdout, success, stderr], without echoing — these run on every `up` and
      # shouldn't spam the log. `config` output is parsed as JSON, so stderr
      # (compose warnings) is kept apart from it. String form is required: compose_base
      # prefixes `OPTK_TESTKIT_ROOT=...` as a shell assignment, and base.yml
      # declares `${OPTK_TESTKIT_ROOT:?...}`.
      #
      # No `capture!` counterpart: callers want their own failure policy (abort
      # with the output for `config`, fail open for `ps`).
      def capture(cmd)
        out, err, status = Open3.capture3(cmd)
        [out, status.success?, err]
      end

      def skip_port_checks?
        env_true?("OPTK_TEST_DOCKER_SKIP_PORT_CHECKS")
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
        output, ok = capture("docker buildx inspect")
        ok ? output[/^Driver:\s*(\S+)/, 1] : nil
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

      # Every task that brings containers up funnels through here, so the host
      # port preflight lives here rather than at the call sites. That is also
      # what makes it correct for with_container_stack, which passes a narrowed
      # profile list — deriving the port set from the `profiles:` argument is
      # automatically right, where deriving it at the call site would not be.
      def compose_up(files:, profiles:, compose_scope:)
        ensure_testkit_initialized!
        bindings = configured_port_bindings(files: files, profiles: profiles, compose_scope: compose_scope)
        ensure_host_ports_available!(bindings, compose_scope: compose_scope)
        remove_created_containers!(files: files, profiles: profiles, compose_scope: compose_scope)
        shell!("#{compose_base(files, compose_scope: compose_scope)} #{profile_flags(profiles)} up -d --wait --wait-timeout #{timeout}")
        mark_compose_started!(compose_scope)
      end

      # A container whose first start failed (a port conflict, say) is left in
      # `created` state, and Docker Engine starts it later with no networking at
      # all (moby/moby#51758, unfixed as of Engine 29.x): healthy by its
      # container-local healthcheck, unreachable from the host. Remove just
      # those before `up`. They never ran, so no logs are lost; running and
      # exited containers are left alone.
      def remove_created_containers!(files:, profiles:, compose_scope:)
        out, ok = capture("#{compose_base(files, compose_scope: compose_scope)} #{profile_flags(profiles)} ps -a --status created -q")
        ids = ok ? out.split : []
        return if ids.empty?

        puts "Removing #{ids.size} container(s) of #{compose_scope} left in `created` state by an earlier failed start (moby/moby#51758)"
        shell!("docker rm -f #{ids.map { |id| Shellwords.escape(id) }.join(" ")}")
      end

      def compose_down(files:, compose_scope:, profiles: [])
        return puts("OPTK_KEEP_CONTAINERS=1 set, skipping docker compose down") if ENV["OPTK_KEEP_CONTAINERS"] == "1"

        cmd = [compose_base(files, compose_scope: compose_scope), profile_flags(profiles), "down"].reject(&:empty?).join(" ")
        shell!(cmd)
      end

      # Resolved host port bindings for a compose selection, straight from
      # `docker compose config`. base.yml stays the single source of truth, and
      # :container mode yields [] for free because runtime/no-ports*.yml strip
      # every `ports` entry — so the guards below are inert there by construction.
      def configured_port_bindings(files:, profiles:, compose_scope:)
        cmd = [
          compose_base(files, compose_scope: compose_scope),
          profile_flags(profiles),
          "config --format json"
        ].reject(&:empty?).join(" ")

        out, ok, err = capture(cmd)
        # Not a false positive worth tolerating: `up` would fail on the same input.
        abort_with("Could not resolve compose config for project #{compose_scope}:\n#{err}#{out}") unless ok

        parsed = parse_compose_config(out, compose_scope: compose_scope)
        services = parsed.is_a?(Hash) ? parsed["services"] : nil
        return [] unless services.is_a?(Hash)

        services.flat_map do |service_name, service|
          ports = service.is_a?(Hash) ? service["ports"] : nil
          Array(ports).filter_map do |port|
            next unless port.is_a?(Hash)

            published = port["published"].to_s[/\d+/]
            next unless published

            {port: published.to_i, host_ip: port["host_ip"].to_s, service: service_name}
          end
        end
      end

      def parse_compose_config(raw, compose_scope:)
        JSON.parse(raw.to_s)
      rescue JSON::ParserError => e
        abort_with("Could not parse compose config JSON for project #{compose_scope}: #{e.message}")
      end

      # Aborts when a host port the stack is about to publish is already taken.
      # Without this, the conflict surfaces as a bare compose bind error naming no
      # culprit — and on Engine 29.x it can leave containers that later come up
      # healthy but unreachable (moby/moby#51758).
      def ensure_host_ports_available!(bindings, compose_scope:)
        return if bindings.empty? || skip_port_checks?

        conflicts = bindings.uniq { |binding| binding[:port] }.filter_map do |binding|
          next unless host_port_taken?(binding)

          holder = docker_port_holder(binding[:port])
          # Our own already-running stack is not a conflict: `up[fs]` followed by
          # `test:docker:fs` is a legitimate sequence, and up/up:all deliberately
          # leave stacks running.
          next if holder && holder[:project] == compose_scope

          {port: binding[:port], service: binding[:service], holder: holder}
        end
        return if conflicts.empty?

        abort_with(port_conflict_message(conflicts, compose_scope: compose_scope))
      end

      def host_port_taken?(binding)
        probe_hosts(binding[:host_ip]).any? { |host| port_bind_fails?(host, binding[:port]) }
      end

      # base.yml publishes without a host_ip, and docker then binds both 0.0.0.0
      # and [::] — so probe both. An explicit host_ip is honored if one ever appears.
      def probe_hosts(host_ip)
        ip = host_ip.to_s.strip
        return [ip] unless ip.empty? || ip == "0.0.0.0" || ip == "::"

        ["0.0.0.0", "::"]
      end

      # Only EADDRINUSE counts as a conflict. IPv6 being unavailable
      # (EAFNOSUPPORT/EADDRNOTAVAIL) or a sandboxed bind (EACCES/EPERM) means
      # "unknown" — allow it through. A false positive blocks a legitimate run; a
      # false negative merely defers to compose's own bind error.
      #
      # TCPServer sets SO_REUSEADDR, so a port in TIME_WAIT does not false-positive.
      def port_bind_fails?(host, port)
        server = TCPServer.new(host, port)
        false
      rescue Errno::EADDRINUSE
        true
      rescue SystemCallError
        false
      ensure
        server&.close
      end

      # Attribution only, and best effort. `--filter publish=` matches live
      # bindings, so nil just means "not a running docker container" — which is
      # still worth reporting, as a non-docker holder. Never let a docker failure
      # here block a run.
      def docker_port_holder(port)
        template = '{{.Names}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}'
        out, ok = capture("docker ps --filter publish=#{port} --format #{Shellwords.escape(template)}")
        return nil unless ok

        line = out.lines.map(&:strip).reject(&:empty?).first
        return nil unless line

        name, project, service = line.split("|", 3)
        {name: name.to_s, project: project.to_s, service: service.to_s}
      end

      def port_conflict_message(conflicts, compose_scope:)
        lines = ["Host port conflict(s) detected before `docker compose up` (project #{compose_scope}):", ""]
        conflicts.each { |conflict| lines << port_conflict_line(conflict) }

        projects = conflicts.filter_map { |conflict| conflict[:holder]&.fetch(:project) }.reject(&:empty?).uniq
        lines << ""
        if projects.empty?
          lines << "Free those ports, then retry."
        else
          lines << "Free those ports, or stop the other stack(s):"
          projects.each { |project| lines << "  docker compose -p #{project} down" }
        end

        lines << ""
        lines << "Container-mode tasks publish no host ports and are unaffected: run the task's"
        lines << "`:container` variant, or set OPTK_RUN_MODE=container for the bare test tasks."
        lines << ""
        lines << "Override with OPTK_TEST_DOCKER_SKIP_PORT_CHECKS=1 (compose up will then fail on bind)."
        lines.join("\n")
      end

      def port_conflict_line(conflict)
        holder = conflict[:holder]
        return format("  %-6s held by a process outside docker", conflict[:port]) if holder.nil? || holder[:name].empty?

        details = ["compose project: #{holder[:project].empty? ? "none" : holder[:project]}"]
        details << "service: #{holder[:service]}" unless holder[:service].empty?
        format("  %-6s held by container %s (%s)", conflict[:port], holder[:name], details.join(", "))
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
