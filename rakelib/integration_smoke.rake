require "ontoportal/testkit/compose_contract"
require "ontoportal/testkit/integration_tasks"
require "ontoportal/testkit/stack_walk"

namespace :test do
  namespace :testkit do
    namespace :integration do
      runner = Ontoportal::Testkit::IntegrationTasks.new

      desc "Run testkit smoke test against a real component checkout (env: OPTK_COMPONENT_PATH, OPTK_COMPONENT_REPO_REF, OPTK_COMPONENT_REPO_BRANCH, OPTK_INTEGRATION_RAKE_TASKS)"
      task :component do
        runner.component(component_path_env: ENV["OPTK_COMPONENT_PATH"] || ENV["GOO_PATH"])
      end

      Ontoportal::Testkit::IntegrationTasks::REPO_TASKS.each do |repo_name|
        desc "Clone #{repo_name} and run testkit integration smoke (env: OPTK_COMPONENT_REPO_ORG, OPTK_COMPONENT_REPO_URL, OPTK_COMPONENT_REPO_REF, OPTK_COMPONENT_REPO_BRANCH, OPTK_INTEGRATION_RAKE_TASKS)"
        task repo_name do
          runner.repo(repo_name.to_s)
        end
      end

      desc "Run integration smoke for all components listed in .ontoportal-testkit.integration.yml components"
      task :configured do
        runner.configured
      end

      namespace :stack do
        walk = Ontoportal::Testkit::StackWalk.new
        Ontoportal::Testkit::StackWalk::TARGETS.each do |gem_name, key|
          desc "Validate a ref of #{gem_name} against every component that depends on it (env: OPTK_#{key}_PATH | OPTK_#{key}_REPO_BRANCH | OPTK_#{key}_REPO_REF [| OPTK_#{key}_REPO_URL], OPTK_#{key}_COMPONENTS, co-overrides OPTK_<SPARQL_CLIENT|GOO|OLD>_PATH or _REPO_*, OPTK_STACK_BASE, OPTK_INTEGRATION_RAKE_TASKS, OPTK_INTEGRATION_FAIL_FAST)"
          task gem_name.tr("-", "_") do
            walk.run(gem_name)
          end
        end
      end

      desc "Alias for test:testkit:integration:stack:sparql_client"
      task sparql_client: "stack:sparql_client"

      desc "Verify the packaged compose files publish the expected host ports (docker compose config only; creates nothing)"
      task :compose_ports do
        Ontoportal::Testkit::ComposeContract.new.run
      end
    end
  end
end
