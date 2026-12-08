require "spec_helper"
require "pathname"
require "yaml"
require "erb"
require "fugit"

RSpec.describe "FEAT-21B Solid Queue zero-Redis production configuration" do
  let(:root_dir) { Pathname.new(__dir__).join("../..").expand_path }
  let(:compose_config) { YAML.safe_load(root_dir.join("compose.production.yml").read) }
  let(:queue_config) { YAML.safe_load(ERB.new(root_dir.join("config/queue.yml").read).result, aliases: true) }
  let(:recurring_config) { YAML.safe_load(root_dir.join("config/recurring.yml").read) }
  let(:production_env) { root_dir.join("config/environments/production.rb").read }
  let(:puma_config) { root_dir.join("config/puma.rb").read }

  describe "compose.production.yml worker service" do
    let(:worker) { compose_config.dig("services", "worker") }

    it "defines an isolated worker service running ./bin/jobs on internal network only" do
      expect(worker).to be_a(Hash)
      expect(worker["command"]).to eq([ "./bin/jobs" ])
      expect(worker["networks"]).to eq([ "internal" ])
      expect(worker["networks"]).not_to include("proxy")
      expect(worker.dig("depends_on", "db", "condition")).to eq("service_healthy")
      expect(worker.dig("depends_on", "web", "condition")).to eq("service_healthy")
    end

    it "does not add any Redis container" do
      expect(compose_config["services"].keys).not_to include("redis")
    end
  end

  describe "config/queue.yml" do
    it "configures frugal worker threads and polling interval for the VPS" do
      worker = queue_config.dig("production", "workers").first
      expect(worker["threads"]).to eq(2)
      expect(worker["processes"]).to eq(1)
      expect(worker["polling_interval"]).to eq(5)
    end
  end

  describe "config/recurring.yml" do
    it "schedules WeeklyPlannerJob every Friday at 4pm America/Caracas" do
      task = recurring_config.dig("production", "weekly_planner_draft")
      expect(task["class"]).to eq("WeeklyPlannerJob")
      expect(task["schedule"]).to eq("every friday at 4pm America/Caracas")

      parsed = Fugit.parse(task["schedule"])
      expect(parsed).to be_a(Fugit::Cron)
      expect(parsed.zone).to eq("America/Caracas")
      expect(parsed.next_time).not_to be_nil
    end

    it "schedules periodic cleanup of finished Solid Queue jobs" do
      cleanup = recurring_config.dig("production", "clear_solid_queue_finished_jobs")
      expect(cleanup["command"]).to include("SolidQueue::Job.clear_finished_in_batches")
    end
  end

  describe "config/environments/production.rb and config/puma.rb" do
    it "uses :solid_queue adapter and supports optional SOLID_QUEUE_IN_PUMA fallback" do
      expect(production_env).to include("config.active_job.queue_adapter = :solid_queue")
      expect(puma_config).to include('plugin :solid_queue if %w[1 true yes].include?(ENV["SOLID_QUEUE_IN_PUMA"].to_s.downcase)')
      expect(root_dir.join("bin/jobs")).to be_executable
    end
  end
end
