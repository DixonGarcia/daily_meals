require "spec_helper"
require "pathname"
require "yaml"

RSpec.describe "FIX-05 Modular Caddy drop-in deployment configuration" do
  let(:root_dir) { Pathname.new(__dir__).join("../..").expand_path }
  let(:caddyfile) { root_dir.join("deploy/Caddyfile").read }
  let(:compose_config) { YAML.safe_load(root_dir.join("compose.production.yml").read) }
  let(:gitignore) { root_dir.join(".gitignore").read }
  let(:ci_workflow) { YAML.safe_load(root_dir.join(".github/workflows/ci.yml").read, aliases: true) }

  describe "deploy/Caddyfile" do
    it "routes DailyMeals via SITE_ADDRESS and imports modular site drop-ins" do
      expect(caddyfile).to include("{$SITE_ADDRESS::80}")
      expect(caddyfile).to include("reverse_proxy web:3000")
      expect(caddyfile).to match(%r{^\s*import /etc/caddy/sites/\*\.caddy\s*$})
    end
  end

  describe "compose.production.yml" do
    it "mounts both deploy/Caddyfile and deploy/caddy.d into the caddy service" do
      caddy_volumes = compose_config.dig("services", "caddy", "volumes")

      expect(caddy_volumes).to include("./deploy/Caddyfile:/etc/caddy/Caddyfile:ro")
      expect(caddy_volumes).to include("./deploy/caddy.d:/etc/caddy/sites:ro")
    end
  end

  describe "deploy/caddy.d directory and .gitignore" do
    it "tracks deploy/caddy.d/README.md while ignoring local site drop-ins" do
      expect(root_dir.join("deploy/caddy.d/README.md")).to be_file
      expect(root_dir.glob("deploy/caddy.d/*.caddy")).to be_empty
      expect(gitignore).to include("/deploy/caddy.d/*")
      expect(gitignore).to include("!/deploy/caddy.d/README.md")
    end
  end

  describe ".github/workflows/ci.yml deploy job" do
    let(:deploy_script) { ci_workflow.dig("jobs", "deploy", "steps").first.fetch("run") }

    it "backs up unexpected local edits to deploy/Caddyfile before git reset and reloads caddy only when Caddyfile changes" do
      expect(deploy_script).to include("git diff --quiet HEAD -- deploy/Caddyfile")
      expect(deploy_script).to include("Caddyfile.local.backup.")
      expect(deploy_script).to include("git rev-parse HEAD:deploy/Caddyfile")
      expect(deploy_script).to include("up -d --force-recreate --no-deps caddy")
    end
  end
end
