require "fileutils"
require "tmpdir"
require_relative "integration_shell"
require_relative "override_vendoring"

module Ontoportal
  module Testkit
    # Maintainer-only integration smoke runner. Clones or copies a consumer
    # component, points it at this testkit checkout, then invokes one or more
    # rake tasks inside the component. Not loaded by consumer repos via
    # `require "ontoportal/testkit/tasks"` — see COMPONENT_TASK_FILES.
    # The cross-stack walk lives in StackWalk.
    class IntegrationTasks
      include OverrideVendoring

      REPO_TASKS = %i[goo ontologies_linked_data ontologies_api].freeze

      def component(component_path_env:)
        source_path = component_path_env.to_s
        abort("Set OPTK_COMPONENT_PATH (or GOO_PATH) to a local component checkout") if source_path.strip.empty?

        source_path = File.expand_path(source_path)
        abort("Component path does not exist: #{source_path}") unless Dir.exist?(source_path)
        gemfile = File.join(source_path, "Gemfile")
        abort("Expected Gemfile in component path: #{source_path}") unless File.exist?(gemfile)

        Dir.mktmpdir("optk-component-smoke-") do |tmpdir|
          workdir = File.join(tmpdir, File.basename(source_path))
          FileUtils.cp_r(source_path, workdir)
          checkout_repo_selector!(workdir: workdir, repo_ref: repo_ref, repo_branch: repo_branch)
          run_component_integration!(name: File.basename(source_path), workdir: workdir)
        end
      end

      def repo(repo_name)
        url = (ENV["OPTK_COMPONENT_REPO_URL"] || "https://github.com/#{repo_org}/#{repo_name}").to_s.strip

        Dir.mktmpdir("optk-#{repo_name}-smoke-") do |tmpdir|
          workdir = File.join(tmpdir, "component")
          clone_component_repo!(repo_url: url, workdir: workdir)
          run_component_integration!(name: repo_name.to_s, workdir: workdir)
        end
      end

      def configured
        components = integration_components
        abort("No integration components configured. Set components in .ontoportal-testkit.integration.yml") if components.empty?
        components.each { |name| repo(name) }
      end

      private

      def integration_tasks
        integration_task_list(default: "test:docker:fs:container")
      end

      def repo_ref
        ENV["OPTK_COMPONENT_REPO_REF"].to_s.strip
      end

      def repo_branch
        ENV["OPTK_COMPONENT_REPO_BRANCH"].to_s.strip
      end

      def integration_components
        integration_config.components.map(&:to_s).map(&:strip).reject(&:empty?).uniq
      end

      def clone_component_repo!(repo_url:, workdir:)
        run_or_abort!(["git", "clone", "--depth", "1", repo_url, workdir], chdir: Dir.pwd)
        checkout_repo_selector!(workdir: workdir, repo_ref: repo_ref, repo_branch: repo_branch)
      end

      def checkout_repo_selector!(workdir:, repo_ref:, repo_branch:)
        if !repo_ref.empty?
          run_or_abort!(["git", "fetch", "--depth", "1", "origin", repo_ref], chdir: workdir)
          run_or_abort!(["git", "checkout", repo_ref], chdir: workdir)
          return
        end
        return if repo_branch.empty?

        run_or_abort!(["git", "fetch", "--depth", "1", "origin", repo_branch], chdir: workdir)
        run_or_abort!(["git", "checkout", "-B", repo_branch, "FETCH_HEAD"], chdir: workdir)
      end

      def run_component_integration!(name:, workdir:)
        # Drop the source checkout's own Bundler settings (local.<gem>
        # overrides, BUNDLE_PATH, ...): they'd change what the smoke run tests.
        FileUtils.rm_rf(File.join(workdir, ".bundle"))

        gemfile = File.join(workdir, "Gemfile")
        unless declares_gem?(File.read(gemfile), "ontoportal_testkit")
          abort(
            "Component Gemfile does not declare ontoportal_testkit. " \
            "Add `gem 'ontoportal_testkit', github: '<org>/ontoportal_testkit', branch: '<branch>'` " \
            "before running integration smoke: #{gemfile}"
          )
        end

        overrides = {"ontoportal_testkit" => testkit_root}
        abort("#{name}: couldn't vendor ontoportal_testkit into #{gemfile}") unless vendor_overrides!(name: name, workdir: workdir, sources: overrides)
        run_or_abort!(unlock_command(overrides.keys), chdir: workdir)
        run_or_abort!(%w[bundle install], chdir: workdir)
        abort("#{name}: ontoportal_testkit doesn't load from #{OVERRIDES_DIR}") unless overrides_loaded?(name: name, workdir: workdir, gem_names: overrides.keys)
        run_testkit_task_or_abort!(task_name: "test:testkit:init[force]", chdir: workdir)
        abort("#{name}: couldn't stage #{OVERRIDES_DIR} in the Dockerfile") unless stage_overrides_in_dockerfile!(name: name, workdir: workdir)

        integration_tasks.each do |task_name|
          run_testkit_task_or_abort!(task_name: task_name, chdir: workdir)
        end
      end
    end
  end
end
