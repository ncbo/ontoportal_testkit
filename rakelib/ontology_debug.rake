require "ontoportal/testkit/ontology_debug_tasks"

# Fully-local "debug an ontology end-to-end" workflow.
# Helpers live on Ontoportal::Testkit::OntologyDebugTasks so consumer components
# don't inherit its methods on Object.
namespace :test do
  namespace :testkit do
    runner = Ontoportal::Testkit::OntologyDebugTasks.new

    namespace :local do
      desc "Start docker deps (test:docker:up:all) and seed a local admin user"
      task :up do
        runner.local_up
      end
    end

    namespace :ontology do
      desc "Import an ontology from a remote BioPortal API into the local triplestore"
      task :import, [:acronym] do |_t, args|
        runner.import(args[:acronym])
      end

      desc "Pull (via pullLocation) and reprocess an already-imported ontology locally"
      task :process, [:acronym] do |_t, args|
        runner.process(args[:acronym])
      end
    end
  end
end
