#!/usr/bin/env ruby
# frozen_string_literal: true

# test/installer_test.rb - tests for the installer layer:
# lib/maf/bootstrap.rb, lib/maf/flow.rb, and lib/maf/setup_agent.rb.
#
# Run: ruby test/installer_test.rb
#
# The tests run bootstrap.rb and the flow.rb generator as subprocesses
# against a disposable project directory. setup_agent.rb is loaded directly
# so its parsing can be unit tested. No external tools (task, git, graphify)
# are required.
require "minitest/autorun"
require_relative "board_guard"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "rbconfig"

ROOT = File.expand_path("..", __dir__)
LIB = File.join(ROOT, "lib", "maf")
BOOTSTRAP = File.join(LIB, "bootstrap.rb")
FLOW = ["-r", File.join(LIB, "flow.rb"), "-e", "Maf::Flow::Generator.new(ARGV).run", "--"].freeze
require File.join(LIB, "setup_agent")
require File.join(LIB, "flow")
load File.join(ROOT, "assets", "vault")

class InstallerTestCase < Minitest::Test
  def setup
    # realpath: bootstrap resolves its target with File.realpath, and on macOS
    # /var is a symlink to /private/var.
    @dir = File.realpath(Dir.mktmpdir("flow-installer-test"))
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def run_ruby(script, *args)
    # VAULT_SKIP: bootstrap's vault auto-start spawns a detached daemon. In a
    # test that daemon would outlive the disposable dir, so keep it off.
    output = IO.popen({ "VAULT_SKIP" => "1", "HOME" => File.join(@dir, "home") }, [RbConfig.ruby, script, *args],
                      err: [:child, :out], &:read)
    [output, $?.exitstatus]
  end
end

class BootstrapTest < InstallerTestCase
  def bootstrap(*args)
    run_ruby(BOOTSTRAP, @dir, "--roles", "architect,backend-developer", *args)
  end

  def taskrc_path = File.join(@dir, ".maf/coordination", "taskrc")

  def test_installs_coordination_layer
    out, status = bootstrap

    assert_equal 0, status, out
    assert File.executable?(File.join(@dir, ".maf", "bin", "coord"))
    refute File.exist?(File.join(@dir, "setup_agent"))
    assert_includes File.read(taskrc_path), "data.location=#{File.join(@dir, ".maf/coordination", "taskdata")}"
  end

  # The flow is a tool, not a part of the project: it writes only .maf/.
  def test_installs_only_the_flow_folder
    out, status = bootstrap

    assert_equal 0, status, out
    assert_equal %w[.maf], Dir.children(@dir)
    assert_equal %w[bin claude coordination env.sh lib], Dir.children(File.join(@dir, ".maf")).sort
  end

  def installed(name) = File.join(@dir, ".maf", "bin", name)

  # The installed scripts load the shared library from .maf/lib, not from this repo.
  def test_installed_scripts_run_with_the_shared_library
    out, status = bootstrap

    assert_equal 0, status, out
    assert File.exist?(File.join(@dir, ".maf", "lib", "maf", "shared", "processes.rb"))
    [%w[coord help], %w[dispatcher --help]].each do |name, arg|
      out, status = run_ruby(installed(name), arg)
      assert_equal 0, status, "#{name}: #{out}"
    end
  end

  def test_a_script_without_the_shared_library_asks_for_maf_update
    bootstrap
    FileUtils.rm_rf(File.join(@dir, ".maf", "lib"))
    out, status = run_ruby(installed("coord"), "help")

    refute_equal 0, status
    assert_includes out, "Run maf update"
  end

  def dashboard_page = run_ruby("-e", "load ARGV[0]; print Dashboard::Page.html", installed("dashboard"))

  # The installed dashboard reads its page from the file next to it.
  def test_installed_dashboard_reads_its_page
    bootstrap
    out, status = dashboard_page

    assert_equal 0, status, out
    assert_includes out, "__TOKEN__"
  end

  def test_a_dashboard_without_its_page_asks_for_maf_update
    bootstrap
    File.delete(installed("dashboard.html"))
    out, status = dashboard_page

    refute_equal 0, status
    assert_includes out, "Run maf update"
  end

  def exclude_lines = File.read(File.join(@dir, ".git", "info", "exclude")).lines.map(&:strip)

  # Nothing of the flow goes into git. The excludes are local to the clone.
  def test_excludes_the_flow_locally_and_leaves_git_files_as_they_are
    system("git", "init", "-q", @dir, exception: true)
    File.write(File.join(@dir, ".gitignore"), "node_modules/\n")
    bootstrap

    assert_includes exclude_lines, ".maf/"
    assert_includes exclude_lines, ".opencode/plugins/board-watch.js"
    assert_equal "node_modules/\n", File.read(File.join(@dir, ".gitignore"))
  end

  def test_env_sh_puts_the_flow_bin_folder_on_the_path
    bootstrap

    out, status = Open3.capture2e("bash", "-c", "source .maf/env.sh && command -v coord && echo $MAF_BIN", chdir: @dir)

    assert_equal 0, status.exitstatus, out
    assert_equal [File.join(@dir, ".maf", "bin", "coord"), File.join(@dir, ".maf", "bin")], out.lines.map(&:strip)
  end

  def test_is_idempotent
    system("git", "init", "-q", @dir, exception: true)
    bootstrap
    taskrc = File.read(taskrc_path)

    out, status = bootstrap

    assert_equal 0, status, out
    assert_equal taskrc, File.read(taskrc_path)
    assert_equal 1, exclude_lines.count(".maf/")
  end

  def test_refuses_a_foreign_coord_script
    FileUtils.mkdir_p(File.join(@dir, ".maf", "bin"))
    File.write(File.join(@dir, ".maf", "bin", "coord"), "# someone else's tool\n")

    out, status = bootstrap

    assert_equal 0, status, out
    assert_includes out, "REFUSE"
    assert_equal "# someone else's tool\n", File.read(File.join(@dir, ".maf", "bin", "coord"))
  end

  # Regression: a pre-existing, non-flow .maf/coordination/taskrc must never be
  # overwritten. It may point at a real Taskwarrior database.
  def test_refuses_a_foreign_taskrc
    FileUtils.mkdir_p(File.dirname(taskrc_path))
    File.write(taskrc_path, "data.location=/home/me/.task\n")

    out, status = bootstrap

    assert_equal 0, status, out
    assert_includes out, "REFUSE"
    assert_equal "data.location=/home/me/.task\n", File.read(taskrc_path)
  end

  def test_force_overwrites_a_foreign_taskrc
    FileUtils.mkdir_p(File.dirname(taskrc_path))
    File.write(taskrc_path, "data.location=/home/me/.task\n")

    out, status = bootstrap("--force")

    assert_equal 0, status, out
    content = File.read(taskrc_path)
    refute_includes content, "/home/me/.task"
    assert_includes content, "data.location="
  end

  # Regression: a marked taskrc from an older install that has no
  # data.location would silently fall back to the global ~/.task database.
  def test_upgrades_a_marked_taskrc_missing_data_location
    FileUtils.mkdir_p(File.dirname(taskrc_path))
    File.write(taskrc_path, "# >>> multi-agent-flow >>>\nuda.role.type=string\n")

    out, status = bootstrap

    assert_equal 0, status, out
    content = File.read(taskrc_path)
    assert_includes content, "data.location=#{File.join(@dir, ".maf/coordination", "taskdata")}"
    assert_includes content, "uda.role.type=string"
  end

  def test_check_writes_nothing
    out, status = bootstrap("--check")

    assert_equal 0, status, out
    assert_includes out, "--check: no changes made."
    refute File.exist?(File.join(@dir, ".maf"))
    refute File.exist?(taskrc_path)
  end

  def write_file(rel, text = "x")
    FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
    File.write(File.join(@dir, rel), text)
  end

  # Older installs kept the graph in .maf/. An update moves it to the project root.
  def test_moves_the_graph_and_the_vault_of_an_older_install_to_the_root
    write_file(".maf/graphify-out/graph.json", "OLD")
    write_file(".maf/graphify-out/obsidian/stray.md")
    write_file(".maf/obsidian/.obsidian/app.json", "settings")

    out, status = bootstrap

    assert_equal 0, status, out
    assert_equal "OLD", File.read(File.join(@dir, "graphify-out", "graph.json"))
    assert_equal "settings", File.read(File.join(@dir, "graphify-out", "obsidian", ".obsidian", "app.json"))
    refute File.exist?(File.join(@dir, "graphify-out", "obsidian", "stray.md"))
    refute File.exist?(File.join(@dir, ".maf", "graphify-out"))
    refute File.exist?(File.join(@dir, ".maf", "obsidian"))
  end

  # A graph that the user built at the root wins over the old one. Both stay.
  def test_keeps_a_graph_that_already_exists_at_the_root
    write_file(".maf/graphify-out/graph.json", "OLD")
    write_file(".maf/obsidian/note.md", "old vault")
    write_file("graphify-out/graph.json", "USER")
    write_file("graphify-out/obsidian/note.md", "user vault")

    out, status = bootstrap

    assert_equal 0, status, out
    assert_equal "USER", File.read(File.join(@dir, "graphify-out", "graph.json"))
    assert_equal "user vault", File.read(File.join(@dir, "graphify-out", "obsidian", "note.md"))
    assert File.exist?(File.join(@dir, ".maf", "graphify-out", "graph.json"))
    assert File.exist?(File.join(@dir, ".maf", "obsidian", "note.md"))
  end

  # Regression: vault auto-start spawns a detached daemon. VAULT_SKIP must stop
  # it, so bootstrap in tests/CI never leaves an orphan process behind.
  def test_vault_skip_prevents_auto_start
    out, status = bootstrap

    assert_equal 0, status, out
    assert_includes out, "skipped (VAULT_SKIP is set)"
    refute File.exist?(File.join(@dir, ".maf/coordination", "vault.pid"))
  end

  # The hooks go into the settings file of the flow. maf start passes it with
  # --settings, so the project's own .claude/settings.json stays as it is.
  def test_adds_the_hooks_to_the_flow_settings_once
    project_settings = File.join(@dir, ".claude", "settings.json")
    FileUtils.mkdir_p(File.dirname(project_settings))
    File.write(project_settings, "{}")
    2.times { assert_equal 0, bootstrap.last }

    hooks = JSON.parse(File.read(File.join(@dir, ".maf", "claude", "settings.json")))["hooks"]
    async = hooks["SessionStart"].map { |entry| entry["hooks"][0] }.select { |hook| hook["asyncRewake"] }
    assert_equal ["ruby .maf/coordination/harness-hooks/board-watch.rb"], async.map { |hook| hook["command"] }
    assert_equal 3, hooks["Stop"].size
    assert_equal "{}", File.read(project_settings)
  end

  # Agent teams in the user settings must not turn a subagent of a flow session into a teammate.
  def test_the_flow_settings_turn_agent_teams_off
    settings = File.join(@dir, ".maf", "claude", "settings.json")
    FileUtils.mkdir_p(File.dirname(settings))
    File.write(settings, JSON.generate("env" => { "KEEP" => "1" }))
    assert_equal 0, bootstrap.last

    env = JSON.parse(File.read(settings))["env"]
    assert_equal({ "KEEP" => "1", "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS" => "0" }, env)
  end

  def opencode_plugin = File.join(@dir, ".opencode", "plugins", "board-watch.js")

  def test_installs_the_opencode_plugin_when_opencode_is_used
    FileUtils.mkdir_p(File.join(@dir, ".opencode"))
    2.times { assert_equal 0, bootstrap.last }

    assert_includes File.read(opencode_plugin), "board-watch-opencode.js - opencode plugin"
  end

  def test_skips_the_opencode_plugin_without_opencode
    assert_equal 0, bootstrap.last

    refute File.exist?(opencode_plugin)
  end

  # The coordination contract lives in the role files. The project's own
  # instruction files stay as they are.
  def test_leaves_claude_md_and_agents_md_as_they_are
    File.write(File.join(@dir, "AGENTS.md"), "# Agents rules\n")
    File.write(File.join(@dir, "CLAUDE.md"), "# Claude rules\n")

    out, status = bootstrap

    assert_equal 0, status, out
    assert_equal "# Agents rules\n", File.read(File.join(@dir, "AGENTS.md"))
    assert_equal "# Claude rules\n", File.read(File.join(@dir, "CLAUDE.md"))
  end

end

class FlowTest < InstallerTestCase
  def flow(*args)
    run_ruby(*FLOW, "--project", @dir, "--no-bootstrap", *args)
  end

  def agent_file = File.join(@dir, ".opencode", "agents", "backend-developer.md")
  def architect_file = File.join(@dir, ".opencode", "agents", "architect.md")
  def manifest = JSON.parse(File.read(File.join(@dir, ".maf/config.json")))

  def test_generates_agent_file_and_manifest
    out, status = flow("--agent", "opencode:backend-developer")

    assert_equal 0, status, out
    assert File.exist?(agent_file)
    assert_equal [{ "harness" => "opencode", "role" => "backend-developer", "model" => nil, "can_edit" => true }],
                 manifest["agents"]
  end

  def agent_specs = manifest["agents"].map { |a| "#{a["harness"]}:#{a["role"]}" }

  def test_rerun_adds_an_agent_and_keeps_the_current_agents
    flow("--agent", "opencode:backend-developer")

    out, status = flow("--agent", "opencode:architect")

    assert_equal 0, status, out
    assert_equal %w[opencode:backend-developer opencode:architect], agent_specs
    assert File.exist?(architect_file)
  end

  def test_rerun_without_agents_regenerates_the_current_agents
    flow("--agent", "opencode:backend-developer")
    File.delete(agent_file)

    out, status = flow

    assert_equal 0, status, out
    assert File.exist?(agent_file)
  end

  def test_remove_drops_an_agent_from_the_manifest
    flow("--agent", "opencode:backend-developer", "--agent", "opencode:architect")

    out, status = flow("--remove", "opencode:architect")

    assert_equal 0, status, out
    assert_equal %w[opencode:backend-developer], agent_specs
  end

  def test_rerun_keeps_a_saved_model_unless_model_overrides_it
    flow("--agent", "opencode:backend-developer:m1")
    flow("--agent", "opencode:architect", "--agent", "opencode:backend-developer")
    assert_equal "m1", manifest["agents"].first["model"]

    flow("--model", "backend-developer=m2")
    assert_equal "m2", manifest["agents"].first["model"]
  end

  def test_rerun_keeps_a_saved_effort_unless_effort_overrides_it
    flow("--agent", "opencode:backend-developer", "--effort", "backend-developer=high")
    assert_includes File.read(stored_agent_file), "variant: high\n"

    flow("--agent", "opencode:architect")
    assert_equal ["high", nil], manifest["agents"].map { |agent| agent["effort"] }

    flow("--effort", "backend-developer=max")
    assert_equal "max", manifest["agents"].first["effort"]
  end

  # --effort ROLE=LEVEL with an --agent of the role does not change the saved agents of the role.
  def test_the_effort_flag_applies_to_the_agents_of_this_run
    flow("--agent", "claude:reviewer", "--effort", "reviewer=max")
    flow("--agent", "hermes:reviewer", "--effort", "reviewer=ultra")
    assert_equal %w[max ultra], manifest["agents"].map { |agent| agent["effort"] }
  end

  def test_an_empty_effort_clears_the_level
    flow("--agent", "claude:tester", "--effort", "tester=max")
    flow("--effort", "tester=")
    assert_nil manifest["agents"].first["effort"]
  end

  def test_a_new_model_keeps_a_level_that_the_harness_lists
    flow("--agent", "claude:tester:sonnet", "--effort", "tester=medium")
    flow("--agent", "claude:tester:haiku")
    assert_equal "medium", manifest["agents"].first["effort"]
  end

  def test_saves_a_claude_model_without_the_provider_prefix
    flow("--agent", "claude:tester:anthropic/claude-opus-5-5")
    assert_equal "claude-opus-5-5", manifest["agents"].first["model"]
  end

  def test_the_missing_model_hint_names_the_form_for_each_harness
    out, = flow("--agent", "opencode:backend-developer", "--agent", "hermes:tester")
    assert_includes out, "--model <role>=<model> (opencode: provider/model; hermes: provider/model)"
  end

  # A role gets its default level only from a harness that lists the level.
  def test_a_role_gets_its_default_effort
    flow("--agent", "claude:tester", "--agent", "claude:architect", "--agent", "opencode:backend-developer")
    assert_equal ["low", "high", nil], manifest["agents"].map { |agent| agent["effort"] }
  end

  def test_warns_about_an_unknown_effort
    out, = flow("--agent", "claude:backend-developer", "--effort", "backend-developer=turbo")
    assert_includes out, "does not list these effort levels"
    assert_includes out, "claude:backend-developer -> turbo"
  end

  def test_is_idempotent
    flow("--agent", "opencode:backend-developer")
    first = File.read(agent_file)

    out, status = flow("--agent", "opencode:backend-developer")

    assert_equal 0, status, out
    assert_includes out, "skip"
    assert_equal first, File.read(agent_file)
  end

  def stored_agent_file = File.join(@dir, ".maf", "agents", "opencode", "backend-developer.md")

  def test_refuses_a_foreign_agent_file
    FileUtils.mkdir_p(File.dirname(stored_agent_file))
    File.write(stored_agent_file, "# hand-written agent\n")

    out, status = flow("--agent", "opencode:backend-developer")

    assert_equal 0, status, out
    assert_includes out, "refuse"
    assert_equal "# hand-written agent\n", File.read(stored_agent_file)
  end

  # The harness folder is a committed relative symlink into .maf/agents/.
  def test_the_harness_folder_is_a_symlink_into_the_flow_folder
    flow("--agent", "opencode:backend-developer", "--agent", "codex:architect")

    assert File.symlink?(File.join(@dir, ".opencode", "agents"))
    assert_equal "../.maf/agents/opencode", File.readlink(File.join(@dir, ".opencode", "agents"))
    assert_equal "../.maf/agents/codex", File.readlink(File.join(@dir, ".codex", "prompts"))
    assert File.exist?(stored_agent_file)
  end

  # opencode asked for each access to /tmp, the board, and git data.
  # The contract lives in the role files, so the project's AGENTS.md needs no maf text.
  def test_each_role_file_holds_the_coordination_contract
    flow("--agent", "opencode:tester", "--agent", "claude:architect")

    %w[opencode/tester.md claude/architect.md].each do |rel|
      assert_includes File.read(File.join(@dir, ".maf", "agents", rel)), "## Multi-agent coordination"
    end
    refute File.exist?(File.join(@dir, "AGENTS.md"))
  end

  # An older maf made the links but did not exclude them. maf update excludes them.
  def test_an_existing_link_is_excluded_on_update
    system("git", "init", "-q", @dir, exception: true)
    FileUtils.mkdir_p(File.join(@dir, ".claude", "agents"))
    File.write(File.join(@dir, ".claude", "agents", "mine.md"), "mine")
    flow("--agent", "claude:architect")
    Maf::LocalExclude.remove(@dir)

    flow("--agent", "claude:architect")

    assert_includes Maf::LocalExclude.listed(File.join(@dir, ".git", "info", "exclude")), ".claude/agents/architect.md"
  end

  # Nothing of the flow goes into git: each harness link is excluded in this clone.
  def test_the_harness_links_are_excluded_locally
    system("git", "init", "-q", @dir, exception: true)
    flow("--agent", "opencode:tester", "--agent", "codex:architect")

    listed = Maf::LocalExclude.listed(File.join(@dir, ".git", "info", "exclude"))
    assert_includes listed, ".opencode/agents"
    assert_includes listed, ".codex/prompts"
    assert_includes listed, ".codex/hooks.json"
  end

  def test_opencode_role_file_allows_the_directories_outside_the_worktree
    flow("--agent", "opencode:tester")

    content = File.read(File.join(@dir, ".maf", "agents", "opencode", "tester.md"))
    assert_includes content, %("/tmp/*": allow)
    assert_includes content, %("#{File.expand_path(@dir)}/.maf/*": allow)
  end

  # Regression: TastingCompanion keeps its own agents in .claude/agents. The
  # harness then found no role file, and the startup prompt named a missing file.
  def test_a_harness_folder_with_foreign_files_gets_a_link_for_each_role_file
    FileUtils.mkdir_p(File.join(@dir, ".opencode", "agents"))
    File.write(File.join(@dir, ".opencode", "agents", "mine.md"), "mine\n")

    out, status = flow("--agent", "opencode:backend-developer")

    assert_equal 0, status, out
    link = File.join(@dir, ".opencode", "agents", "backend-developer.md")
    assert_equal "../../.maf/agents/opencode/backend-developer.md", File.readlink(link)
    assert_equal File.read(stored_agent_file), File.read(link)
    assert_equal "mine\n", File.read(File.join(@dir, ".opencode", "agents", "mine.md"))
  end

  def test_an_own_file_with_the_role_name_stays_and_the_run_warns
    FileUtils.mkdir_p(File.join(@dir, ".opencode", "agents"))
    File.write(File.join(@dir, ".opencode", "agents", "backend-developer.md"), "mine\n")

    out, = flow("--agent", "opencode:backend-developer")

    assert_includes out, "own files named backend-developer.md"
    assert_equal "mine\n", File.read(File.join(@dir, ".opencode", "agents", "backend-developer.md"))
  end

  def test_the_link_of_a_removed_role_is_pruned
    FileUtils.mkdir_p(File.join(@dir, ".opencode", "agents"))
    File.write(File.join(@dir, ".opencode", "agents", "mine.md"), "mine\n")
    File.symlink("../../.maf/agents/opencode/gone.md", File.join(@dir, ".opencode", "agents", "gone.md"))

    flow("--agent", "opencode:backend-developer")

    refute File.symlink?(File.join(@dir, ".opencode", "agents", "gone.md"))
  end

  def test_the_symlink_is_not_rewritten_on_a_rerun
    flow("--agent", "opencode:backend-developer")
    before = File.lstat(File.join(@dir, ".opencode", "agents")).ino

    flow("--agent", "opencode:backend-developer")

    assert_equal before, File.lstat(File.join(@dir, ".opencode", "agents")).ino
  end

  # Regression: the manifest must not embed the absolute default hermes skills
  # path. It is a home-directory path that would leak into a committed file.
  def test_manifest_omits_the_default_hermes_dir
    flow("--agent", "opencode:backend-developer")

    refute manifest.key?("hermes_dir")
  end

  def test_manifest_records_a_custom_hermes_dir
    custom = File.join(@dir, "custom-hermes")
    out, status = flow("--agent", "hermes:reviewer", "--hermes-dir", custom)

    assert_equal 0, status, out
    assert_equal custom, manifest["hermes_dir"]
  end

  def test_architect_prompt_adds_tasks_with_the_role_flag
    out, status = flow("--agent", "opencode:architect")

    assert_equal 0, status, out
    content = File.read(architect_file)
    assert_includes content, "coord add --role <role>"
    refute_match(/COORD_AGENT|coord add --agent/, content)
  end

  # The dispatcher adds the report block rule to each dispatched prompt.
  # The role files do not repeat it: each model call would send it again.
  def test_role_files_leave_the_report_block_to_the_dispatcher
    out, status = flow("--agent", "claude:backend-developer", "--agent", "opencode:architect")

    assert_equal 0, status, out
    [File.join(@dir, ".claude", "agents", "backend-developer.md"), architect_file].each do |path|
      refute_includes File.read(path), "<report>"
    end
  end

  def test_bootstrap_contract_uses_the_new_names
    contract = File.read(File.join(ROOT, "assets", "agents-contract.md"))

    refute_match(/COORD_AGENT|--agent ROLE|coordination\/hooks\//, contract)
    assert_includes contract, "COORD_ROLE"
  end

  # Regression: the architect prompt used to tell the architect to take goals
  # only from the project manager even when no project-manager role was set up,
  # so it pointed at an inbox nobody runs and refused the user's request.
  def test_architect_prompt_points_to_the_project_manager_when_pm_is_present
    out, status = flow("--agent", "opencode:architect", "--agent", "opencode:project-manager")

    assert_equal 0, status, out
    content = File.read(architect_file)
    assert_includes content, "Read goals from the project manager"
    assert_includes content, "coord msg --from architect project-manager"
    refute_includes content, "no project manager"
  end

  def test_architect_prompt_takes_user_requests_when_no_pm_is_present
    out, status = flow("--agent", "opencode:architect", "--agent", "opencode:backend-developer")

    assert_equal 0, status, out
    content = File.read(architect_file)
    assert_includes content, "Read the user's request"
    assert_includes content, "no project manager"
    refute_includes content, "coord msg --from architect project-manager"
  end

  # Regression: bootstrap ran before flow wrote .claude/agents/. Bootstrap saw
  # no .claude/ directory and skipped the Claude hooks, so idle Claude agents
  # had no board watcher and never woke up.
  def test_claude_agent_gets_board_watch_hooks_on_a_fresh_project
    out, status = run_ruby(*FLOW, "--project", @dir, "--agent", "claude:backend-developer")

    assert_equal 0, status, out
    settings = JSON.parse(File.read(File.join(@dir, ".maf", "claude", "settings.json")))
    commands = settings["hooks"]["SessionStart"].map { |entry| entry["hooks"][0]["command"] }
    assert_includes commands, "ruby .maf/coordination/harness-hooks/board-watch.rb"
  end

  def test_claude_worker_stops_and_the_board_watcher_wakes_it
    out, status = flow("--agent", "claude:backend-developer")

    assert_equal 0, status, out
    content = File.read(File.join(@dir, ".claude", "agents", "backend-developer.md"))
    assert_includes content, "The board watcher wakes you"
    refute_includes content, "coord next --wait"
  end

  # The opencode board-watch plugin wakes an idle session. A wait loop would
  # cost one model call at each timeout.
  def test_opencode_worker_stops_and_the_plugin_wakes_it
    out, status = flow("--agent", "opencode:backend-developer")

    assert_equal 0, status, out
    content = File.read(File.join(@dir, ".maf", "agents", "opencode", "backend-developer.md"))
    assert_includes content, "The board watcher wakes you"
    refute_includes content, "coord next --wait"
  end

  # Cursor has no hook that wakes an idle session, so the worker waits in coord.
  def test_cursor_role_file_is_a_cursor_subagent
    out, status = flow("--agent", "cursor:reviewer")

    assert_equal 0, status, out
    content = File.read(File.join(@dir, ".cursor", "agents", "reviewer.md"))
    assert_includes content, "name: reviewer"
    assert_includes content, "readonly: true"
    assert_includes content, "coord next --wait"
    assert_equal File.join("..", ".maf", "agents", "cursor"), File.readlink(File.join(@dir, ".cursor", "agents"))
  end

  # Codex returns a long tool call to the model about every 30 seconds. The
  # worker arms the stop hook with `coord await`, and the hook waits instead.
  def test_codex_worker_waits_in_the_stop_hook
    out, status = flow_with_home("--agent", "codex:backend-developer")

    assert_equal 0, status, out
    content = File.read(File.join(@dir, ".codex", "prompts", "backend-developer.md"))
    assert_includes content, "run `coord await`. Then end your turn."
    refute_includes content, "coord next --wait"
  end

  # The project manager waits for reports without a model call: no poll loop.
  def test_codex_project_manager_waits_in_the_stop_hook
    out, status = flow_with_home("--agent", "codex:project-manager")

    assert_equal 0, status, out
    content = File.read(File.join(@dir, ".codex", "prompts", "project-manager.md"))
    assert_includes content, "To wait for reports, run `coord await`"
    assert_includes content, "Never poll with sleep"
  end

  # After `coord await`, the stop hook can wait for 55 minutes.
  def test_codex_stop_hook_gets_a_long_timeout
    out, status = flow_with_home("--agent", "codex:backend-developer")
    assert_equal 0, status, out
    hooks = JSON.parse(File.read(File.join(@dir, ".codex/hooks.json")))["hooks"]["Stop"].flat_map { _1["hooks"] }
    assert_equal 3600, hooks.find { |hook| hook["command"].include?("next-task.rb") }["timeout"]
  end

  def test_codex_hooks_stay_in_the_project
    out, status = flow_with_home("--agent", "codex:backend-developer")
    assert_equal 0, status, out
    assert File.exist?(File.join(@dir, ".codex/hooks.json"))
    refute File.exist?(File.join(@dir, "home/.codex/hooks.json"))
    assert File.exist?(File.join(@dir, ".maf/coordination/harness-hooks/session-guard.rb"))
  end

  def sandbox_policy = JSON.parse(File.read(File.join(@dir, ".maf/sandbox.json")))

  def test_a_new_install_sandboxes_the_dispatched_runs
    out, status = flow("--agent", "opencode:architect")

    assert_equal 0, status, out
    assert_equal({ "mode" => "auto", "scope" => "dispatch" }, sandbox_policy)
    assert_includes out, "Sandbox: auto, scope dispatch"
  end

  def test_the_sandbox_flags_choose_the_policy_of_a_new_install
    out, status = flow("--agent", "opencode:architect", "--sandbox", "off")

    assert_equal 0, status, out
    assert_equal({ "mode" => "off", "scope" => "dispatch" }, sandbox_policy)
  end

  def test_a_new_install_keeps_the_keys_of_an_existing_policy
    FileUtils.mkdir_p(File.join(@dir, ".maf"))
    File.write(File.join(@dir, ".maf/sandbox.json"), '{ "mode": "seatbelt", "write": ["~/.npm"] }')

    flow("--agent", "opencode:architect")

    assert_equal({ "mode" => "seatbelt", "scope" => "dispatch", "write" => ["~/.npm"] }, sandbox_policy)
  end

  def test_a_later_run_keeps_the_policy_without_a_sandbox_flag
    flow("--agent", "opencode:architect", "--sandbox-scope", "all")
    File.delete(File.join(@dir, ".maf/sandbox.json"))

    out, status = flow("--agent", "opencode:backend-developer")

    assert_equal 0, status, out
    refute File.exist?(File.join(@dir, ".maf/sandbox.json"))
  end

  def test_a_later_sandbox_flag_changes_only_its_key
    flow("--agent", "opencode:architect", "--sandbox-scope", "all")

    out, status = flow("--sandbox", "off")

    assert_equal 0, status, out
    assert_equal({ "mode" => "off", "scope" => "all" }, sandbox_policy)
  end

  def test_an_unknown_sandbox_mode_stops_the_run
    out, status = flow("--agent", "opencode:architect", "--sandbox", "on")

    refute_equal 0, status
    assert_includes out, "unknown sandbox mode 'on'"
    refute File.exist?(File.join(@dir, ".maf/config.json"))
  end

  def test_check_writes_no_sandbox_policy
    flow("--agent", "opencode:architect", "--check")

    refute File.exist?(File.join(@dir, ".maf/sandbox.json"))
  end

  # Keep harness settings in a separate test home.
  def flow_with_home(*args)
    env = { "VAULT_SKIP" => "1", "HOME" => File.join(@dir, "home") }
    output = IO.popen(env, [RbConfig.ruby, *FLOW, "--project", @dir, "--no-bootstrap", *args],
                      err: [:child, :out], &:read)
    [output, $?.exitstatus]
  end
end

class VaultTest < Minitest::Test
  def test_poll_interval_has_a_floor
    assert_operator Vault::POLL, :>=, Vault::MIN_POLL
  end

  # The watcher re-exports only when graph.json changed; every export
  # rewrites the Obsidian notes and makes Obsidian reload them.
  def test_tick_exports_only_when_the_graph_changes
    exports = 0
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(Vault::GRAPH_DIR)
        File.write(Vault::GRAPH, "{}")
        with_daemon_stubs(-> { exports += 1 }) do
          seen = Vault::Daemon.tick(nil)
          Vault::Daemon.tick(seen)
        end
      end
    end
    assert_equal 1, exports
  end

  def with_daemon_stubs(on_export)
    daemon = Vault::Daemon.singleton_class
    original = Vault::Daemon.method(:export)
    daemon.define_method(:system) { |*| true }
    daemon.define_method(:sleep) { |*| }
    daemon.define_method(:export) { on_export.call }
    yield
  ensure
    daemon.remove_method(:system, :sleep)
    daemon.define_method(:export, original)
  end
  # Regression: the Obsidian output dir shared its name with the `vault`
  # launcher script, so `graphify export obsidian --dir vault` failed with
  # FileExistsError. The two names must differ.
  def test_obsidian_dir_does_not_collide_with_the_launcher_name
    refute_equal "vault", Vault::DIR
  end

  # Regression: the wrapper called `graphify . --obsidian --obsidian-dir ...
  # --watch --mcp`, flags that graphify 0.9 removed. The export is now a
  # subcommand.
  def test_export_uses_the_current_graphify_subcommand
    assert_equal ["graphify", "export", "obsidian", "--dir", Vault::DIR], Vault::EXPORT_CMD
  end

  def test_no_removed_graphify_flags_are_used
    commands = (Vault::EXTRACT_CMD + Vault::UPDATE_CMD + Vault::EXPORT_CMD).join(" ")
    refute_match(/--obsidian-dir|--mcp|--watch|--obsidian\b/, commands)
  end
end

class SetupAgentTest < Minitest::Test
  def test_role_without_a_worker_suffix_defaults_to_one
    parsed = Maf::SetupAgent::Args.parse(%w[opencode backend-developer])

    assert_equal "opencode", parsed.harness
    assert_equal "backend-developer", parsed.role
    assert_equal "1", parsed.worker_id
    assert_equal "backend-developer-1", parsed.worker
    assert_nil parsed.model
  end

  def test_role_with_a_worker_suffix_and_a_model
    parsed = Maf::SetupAgent::Args.parse(["claude", "reviewer_2", "model:openrouter/x"])

    assert_equal "reviewer", parsed.role
    assert_equal "2", parsed.worker_id
    assert_equal "reviewer-2", parsed.worker
    assert_equal "openrouter/x", parsed.model
  end

  def test_model_flag
    parsed = Maf::SetupAgent::Args.parse(["opencode", "reviewer", "--model", "openrouter/x"])

    assert_equal "openrouter/x", parsed.model
    refute parsed.dispatch
    assert_empty parsed.dispatcher_args
  end

  # A dispatched instance defaults to worker "bot", so it never shares a
  # worktree with the interactive instance <role>-1.
  def test_dispatch_defaults_the_worker_to_bot
    parsed = Maf::SetupAgent::Args.parse(%w[hermes tester --dispatch])

    assert parsed.dispatch
    assert_equal "tester-bot", parsed.worker
  end

  def test_dispatch_forwards_other_flags_to_the_dispatcher
    parsed = Maf::SetupAgent::Args.parse(%w[hermes tester_2 --dispatch --model m --cache-window 1500 --once])

    assert_equal "m", parsed.model
    assert_equal "tester-2", parsed.worker
    assert_equal %w[--cache-window 1500 --once], parsed.dispatcher_args
  end

  def test_dispatch_may_come_first
    parsed = Maf::SetupAgent::Args.parse(%w[--dispatch hermes tester])

    assert parsed.dispatch
    assert_equal "hermes", parsed.harness
  end

  # Regression: a trailing `--model` with no value became the model name.
  def test_model_flag_needs_a_value
    assert_raises(SystemExit) { capture_io { Maf::SetupAgent::Args.parse(%w[hermes tester --dispatch --model]) } }
    assert_raises(SystemExit) { capture_io { Maf::SetupAgent::Args.parse(%w[hermes tester --dispatch --model --once]) } }
  end

  def test_dispatcher_flags_need_dispatch
    assert_raises(SystemExit) { capture_io { Maf::SetupAgent::Args.parse(%w[claude reviewer --interval 5]) } }
  end

  def test_dispatch_runs_the_main_dispatcher_with_harness_model_and_flags
    parsed = Maf::SetupAgent::Args.parse(%w[claude reviewer --dispatch --effort high --model sonnet --interval 30])
    ran = nil
    root = nil
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        root = Dir.pwd
        FileUtils.mkdir_p(".maf/bin")
        FileUtils.touch(".maf/bin/dispatcher")
        with_exec_stub(->(cmd) { ran = cmd }) { Maf::SetupAgent::Dispatch.launch(parsed) }
      end
    end
    assert_equal [RbConfig.ruby, File.join(root, ".maf/bin/dispatcher"), "reviewer", "--harness", "claude",
                  "--model", "sonnet", "--effort", "high", "--interval", "30"], ran
  end

  def wait_for_log(log, limit: 10)
    deadline = Time.now + limit
    sleep 0.1 until (File.exist?(log) && !File.zero?(log)) || Time.now > deadline
  end

  def test_detached_dispatcher_gets_the_worktree_as_pwd
    Dir.mktmpdir do |dir|
      worktree = File.realpath(dir)
      log = File.join(worktree, "out.log")
      Dir.chdir(worktree) do
        Maf::SetupAgent::Dispatch.spawn_detached(["printenv", "PWD"], log)
        wait_for_log(log)
      end
      assert_equal worktree, File.read(log).strip
    end
  end

  def test_dispatch_aborts_without_a_committed_dispatcher
    parsed = Maf::SetupAgent::Args.parse(%w[claude reviewer --dispatch])
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) { assert_raises(SystemExit) { capture_io { Maf::SetupAgent::Dispatch.launch(parsed) } } }
    end
  end

  def with_exec_stub(stub)
    launcher = Maf::SetupAgent::Launcher.singleton_class
    original = Maf::SetupAgent::Launcher.method(:exec_or_die)
    launcher.define_method(:exec_or_die) { |cmd| stub.call(cmd) }
    yield
  ensure
    launcher.define_method(:exec_or_die, original)
  end

  # Worktrees live inside the project, under <project>/.maf/worktrees/<slug>.
  def test_worktree_dir_is_inside_the_project
    assert_equal "/tmp/myproject/.maf/worktrees/tester-1",
                 Maf::SetupAgent::Worktree.dir_for("/tmp/myproject", "tester-1")
  end

  def test_manifest_verifies_a_known_agent_and_fills_its_model_and_effort
    manifest = Maf::SetupAgent::Manifest.new(
      [{ "harness" => "opencode", "role" => "backend-developer", "model" => "m", "effort" => "high" }]
    )

    manifest.verify!("opencode", "backend-developer")
    args = manifest.fill(Maf::SetupAgent::Args.parse(%w[opencode backend-developer]))
    assert_equal %w[m high], [args.model, args.effort]
  end

  def test_the_flags_win_over_the_saved_model_and_effort
    manifest = Maf::SetupAgent::Manifest.new([{ "harness" => "claude", "role" => "tester", "model" => "m",
                                                "effort" => "high" }])
    args = manifest.fill(Maf::SetupAgent::Args.parse(%w[claude tester --model n --effort low]))
    assert_equal %w[n low], [args.model, args.effort]
  end

  def test_manifest_rejects_an_unknown_agent
    manifest = Maf::SetupAgent::Manifest.new([])

    assert_raises(SystemExit) { capture_io { manifest.verify!("opencode", "nope") } }
  end

  # maf add keeps the current agents, so the hint names only the missing agent.
  def test_manifest_rejection_prints_the_maf_add_command
    manifest = Maf::SetupAgent::Manifest.new([{ "harness" => "claude", "role" => "reviewer" }])

    _out, err = capture_io { assert_raises(SystemExit) { manifest.verify!("opencode", "frontend-developer") } }
    assert_includes err, "maf add opencode:frontend-developer"
    refute_includes err, "claude:reviewer"
  end

  # maf start runs the command and the environment of the harness file.
  def test_the_launcher_runs_the_command_of_the_harness
    harness = Maf::Shared::Harness.fetch("cursor")
    calls = []
    with_exec_stub(->(cmd) { calls << cmd }) { Maf::SetupAgent::Launcher.launch(harness, "tester", "m", "high") }
    assert_equal harness.launch("tester", "m", "high"), calls.first
  end

  # Without "scope": "all", an interactive session runs on the host also when the sandbox is on.
  def test_the_launcher_does_not_sandbox_an_interactive_session
    harness = Maf::Shared::Harness.fetch("claude")
    calls = []
    in_policy("mode" => "seatbelt") do
      with_exec_stub(->(cmd) { calls << cmd }) { Maf::SetupAgent::Launcher.launch(harness, "tester", "m") }
    end
    assert_equal harness.launch("tester", "m"), calls.first
  end

  def test_the_scope_all_puts_an_interactive_session_in_the_sandbox
    skip "sandbox-exec is macOS only" unless File.executable?("/usr/bin/sandbox-exec")
    harness = Maf::Shared::Harness.fetch("claude")
    relayed = []
    with_relay_stub(->(cmd) { (relayed << cmd) && 0 }) do
      in_policy("mode" => "seatbelt", "scope" => "all") do
        capture_io { assert_raises(SystemExit) { Maf::SetupAgent::Launcher.launch(harness, "tester", "m") } }
      end
    end
    assert_equal "/usr/bin/sandbox-exec", relayed.first&.first
  end

  def with_relay_stub(stub)
    launcher = Maf::SetupAgent::Launcher.singleton_class
    original = Maf::SetupAgent::Launcher.method(:relay_or_die)
    launcher.define_method(:relay_or_die) { |cmd| stub.call(cmd) }
    yield
  ensure
    launcher.define_method(:relay_or_die, original)
  end

  def in_policy(policy, &block)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".maf"))
      File.write(File.join(dir, ".maf", "sandbox.json"), JSON.generate(policy))
      Dir.chdir(dir, &block)
    end
  end
end

# HermesHook answers the two questions the installer must not guess: is the
# hook declared in the Hermes config, and is it approved. Hermes ties the
# approval to the script version, so an updated script needs a new approval.
# Every method takes a path, so fixtures cover the logic with no Hermes install.
class HermesHookTest < Minitest::Test
  def setup
    @dir = File.realpath(Dir.mktmpdir("hermes-hook-test"))
    @script = File.join(@dir, "next-task.sh")
    File.write(@script, "#!/bin/sh\n")
    @config = File.join(@dir, "config.yaml")
    @allowlist = File.join(@dir, "allowlist.json")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_declared_when_the_config_names_the_script
    File.write(@config, "hooks:\n  on_session_end:\n    - command: #{@script}\n")

    assert Maf::Flow::HermesHook.declared?(@config, @script)
  end

  def test_not_declared_without_a_config_file
    refute Maf::Flow::HermesHook.declared?(@config, @script)
  end

  def test_not_declared_when_the_config_names_another_hook
    File.write(@config, "hooks:\n  on_session_end:\n    - command: /tmp/other-hook.sh\n")

    refute Maf::Flow::HermesHook.declared?(@config, @script)
  end

  def test_approved_for_a_matching_entry
    write_allowlist(recorded: recorded)

    assert Maf::Flow::HermesHook.approved?(@allowlist, @script, File.mtime(@script))
  end

  # Hermes records the approval time rounded to microseconds. Ruby reports the
  # file time with finer precision, so an exact match would never hold.
  def test_approved_when_the_recorded_time_is_one_microsecond_late
    write_allowlist(recorded: recorded(0.000_001))

    assert Maf::Flow::HermesHook.approved?(@allowlist, @script, File.mtime(@script))
  end

  def test_not_approved_after_the_script_changes
    write_allowlist(recorded: recorded(-60))

    refute Maf::Flow::HermesHook.approved?(@allowlist, @script, File.mtime(@script))
  end

  def test_not_approved_for_another_event
    write_allowlist(recorded: recorded, event: "pre_tool_call")

    refute Maf::Flow::HermesHook.approved?(@allowlist, @script, File.mtime(@script))
  end

  def test_not_approved_without_an_allowlist_file
    refute Maf::Flow::HermesHook.approved?(@allowlist, @script, File.mtime(@script))
  end

  def test_not_approved_without_a_recorded_time
    write_allowlist(recorded: nil)

    refute Maf::Flow::HermesHook.approved?(@allowlist, @script, File.mtime(@script))
  end

  def test_not_approved_when_the_allowlist_is_corrupt
    File.write(@allowlist, "{ not json")

    refute Maf::Flow::HermesHook.approved?(@allowlist, @script, File.mtime(@script))
  end

  def test_config_command_names_the_hook_and_the_event
    command = Maf::Flow::HermesHook.config_command(@script)

    assert_includes command, "hermes config set hooks.on_session_end"
    assert_includes command, @script
    assert_includes command, "timeout"
  end

  def recorded(offset = 0)
    (File.mtime(@script) + offset).utc.iso8601(6)
  end

  def write_allowlist(recorded:, event: "on_session_end")
    entry = { "approved_at" => Time.now.utc.iso8601(6), "command" => @script,
              "event" => event, "script_mtime_at_approval" => recorded }
    File.write(@allowlist, JSON.pretty_generate("approvals" => [entry]))
  end
end

# HermesEnvSetup checks that the Hermes gateway passes the flow variables to the agent commands.
class HermesEnvSetupTest < Minitest::Test
  def setup
    @dir = File.realpath(Dir.mktmpdir("hermes-env-test"))
    @config = File.join(@dir, "config.yaml")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def setup_for(yaml)
    File.write(@config, yaml)
    Maf::Flow::HermesEnvSetup.new(@config)
  end

  def test_no_step_when_the_list_has_all_names
    names = Maf::Flow::HermesEnvSetup::NAMES.map { |name| "    - #{name}\n" }.join
    out, = capture_io { refute setup_for("terminal:\n  client_env_passthrough:\n#{names}").install }

    assert_includes out, "hermes env ready"
  end

  def test_the_step_keeps_the_names_of_the_user
    out, = capture_io { assert setup_for("terminal:\n  client_env_passthrough: [MY_VAR]\n").install }

    assert_includes out, %(client_env_passthrough '["MY_VAR","COORD_DIR",)
  end

  def test_a_missing_or_broken_config_gives_the_step
    out, = capture_io { assert Maf::Flow::HermesEnvSetup.new(File.join(@dir, "none.yaml")).install }

    assert_includes out, %(client_env_passthrough '["COORD_DIR",)
    assert_empty setup_for("terminal: [").listed
  end
end

# The commit guard is a git pre-commit hook. It blocks commits by roles with
# can_edit false. `git merge` does not run pre-commit, so merges still pass.
class CommitGuardTest < InstallerTestCase
  HOOK = File.join(ROOT, "assets", "git-hooks", "pre-commit")

  def setup
    super
    skip "git not installed" unless system("git", "--version", out: File::NULL)
    git("init", "-q", "-b", "main")
    commit("init")
  end

  def git(*args, env: {})
    system(env, "git", "-C", @dir, "-c", "user.email=t@t", "-c", "user.name=t", *args,
           out: File::NULL, err: File::NULL)
  end

  def commit(message, env: {}) = git("commit", "-q", "--allow-empty", "-m", message, env: env)
  def hook_path = File.join(@dir, ".git", "hooks", "pre-commit")

  def install_guard
    FileUtils.cp(HOOK, hook_path)
    agents = [{ role: "reviewer", can_edit: false }, { role: "tester", can_edit: true }]
    FileUtils.mkdir_p(File.join(@dir, ".maf"))
    File.write(File.join(@dir, ".maf/config.json"), JSON.generate(agents: agents))
  end

  def test_refuses_a_commit_by_a_read_only_role
    install_guard

    refute commit("review edit", env: { "COORD_ROLE" => "reviewer" })
  end

  def test_allows_a_commit_by_an_editing_role_and_by_a_human
    install_guard

    assert commit("tester edit", env: { "COORD_ROLE" => "tester" })
    assert commit("human edit")
  end

  def test_allows_a_merge_by_a_read_only_role
    install_guard
    git("checkout", "-q", "-b", "task/1")
    commit("task work")
    git("checkout", "-q", "main")
    commit("other work")

    assert git("merge", "-q", "--no-edit", "task/1", env: { "COORD_ROLE" => "reviewer" })
  end

  def bootstrap(*args) = run_ruby(BOOTSTRAP, @dir, "--roles", "architect", *args)

  def test_bootstrap_installs_the_guard
    out, status = bootstrap

    assert_equal 0, status, out
    assert File.executable?(hook_path)
    assert_includes File.read(hook_path), "commit-guard - git pre-commit hook"
  end

  def test_bootstrap_keeps_a_foreign_hook_even_with_force
    File.write(hook_path, "#!/bin/sh\nmake lint\n")

    out, = bootstrap("--force")

    assert_equal "#!/bin/sh\nmake lint\n", File.read(hook_path)
    assert_includes out, "the commit guard is off"
  end
end

# The doc-graph refresh runs from the shared git hooks. A foreign post-commit
# hook (graphify installs one) must stay; the installer owns only its block.
class DocGraphHookTest < InstallerTestCase
  def setup
    super
    skip "git not installed" unless system("git", "--version", out: File::NULL)
    system("git", "-C", @dir, "init", "-q", exception: true)
  end

  def bootstrap(*args) = run_ruby(BOOTSTRAP, @dir, "--roles", "architect", *args)

  def hook(name) = File.join(@dir, ".git", "hooks", name)

  def test_installs_the_refresh_script
    out, status = bootstrap

    assert_equal 0, status, out
    script = File.join(@dir, ".maf/bin", "doc-graph-refresh")
    assert File.executable?(script)
    assert_includes File.read(script), "doc-graph-refresh - rebuild the knowledge graph after a markdown change."
  end

  def test_appends_the_block_to_both_hooks
    bootstrap

    %w[post-commit post-merge].each do |name|
      assert_includes File.read(hook(name)), "doc-graph-refresh\" #{name}"
      assert File.executable?(hook(name))
    end
  end

  def test_keeps_a_foreign_post_commit_hook
    FileUtils.mkdir_p(File.dirname(hook("post-commit")))
    File.write(hook("post-commit"), "#!/bin/sh\nmake lint\n")

    bootstrap

    content = File.read(hook("post-commit"))
    assert_includes content, "make lint"
    assert_includes content, ">>> multi-agent-flow >>>"
    assert_operator content.index(">>> multi-agent-flow >>>"), :<, content.index("make lint")
  end

  def test_skips_a_foreign_hook_with_a_non_sh_shebang
    FileUtils.mkdir_p(File.dirname(hook("post-commit")))
    File.write(hook("post-commit"), "#!/usr/bin/env ruby\nputs 1\n")

    out, = bootstrap

    assert_equal "#!/usr/bin/env ruby\nputs 1\n", File.read(hook("post-commit"))
    assert_includes out, "non-sh shebang"
  end

  def test_check_lists_the_new_hook
    out, = bootstrap("--check")

    assert_includes out, "doc-graph-refresh"
    assert_includes out, "post-commit"
    assert_includes out, "post-merge"
  end

  def test_rerun_keeps_one_block
    bootstrap
    bootstrap

    assert_equal 1, File.read(hook("post-commit")).scan(">>> multi-agent-flow >>>").size
  end
end

# MemoryBranchTest checks that bootstrap makes graphify-out/memory/ a
# worktree of the orphan branch maf/memory (ADR 0006).
class MemoryBranchTest < InstallerTestCase
  def setup
    super
    @project = File.join(@dir, "project")
    init_repo(@project)
  end

  def init_repo(dir)
    FileUtils.mkdir_p(dir)
    git(dir, "init", "-q", "-b", "main")
    git(dir, "config", "user.email", "t@t")
    git(dir, "config", "user.name", "t")
    git(dir, "commit", "-q", "--allow-empty", "-m", "init")
  end

  def git(dir, *args) = system("git", "-C", dir, *args, out: File::NULL, err: File::NULL) || raise("git #{args}")
  def git_out(dir, *args) = IO.popen(["git", "-C", dir, *args], err: File::NULL, &:read).strip
  def memory = File.join(@project, "graphify-out", "memory")
  def bootstrap = run_ruby(BOOTSTRAP, @project, "--roles", "architect")

  def test_the_memory_folder_is_a_worktree_of_an_orphan_branch
    out, status = bootstrap

    assert_equal 0, status, out
    assert_equal "maf/memory", git_out(memory, "branch", "--show-current")
    refute system("git", "-C", @project, "merge-base", "main", "maf/memory", out: File::NULL)
    assert_empty git_out(@project, "status", "--porcelain")
  end

  def test_the_notes_of_an_older_install_move_into_the_branch
    FileUtils.mkdir_p(memory)
    File.write(File.join(memory, "query_1.md"), "note")

    bootstrap

    assert_equal "query_1.md", git_out(memory, "ls-files")
    refute File.exist?("#{memory}.old")
  end

  def test_a_second_install_keeps_the_worktree
    bootstrap
    out, status = bootstrap

    assert_equal 0, status, out
    assert_equal "1", git_out(@project, "rev-list", "--count", "maf/memory")
  end

  def test_a_clone_takes_the_branch_from_origin
    bootstrap
    File.write(File.join(memory, "query_1.md"), "note")
    git(memory, "add", "-A")
    git(memory, "commit", "-q", "-m", "note")
    clone = File.join(@dir, "clone")
    git(@dir, "clone", "-q", @project, clone)
    git(clone, "config", "user.email", "t@t")

    run_ruby(BOOTSTRAP, clone, "--roles", "architect")

    assert_equal "note", File.read(File.join(clone, "graphify-out", "memory", "query_1.md"))
  end

  def test_a_folder_inside_another_repository_gets_no_branch
    inner = File.join(@project, "sub")
    FileUtils.mkdir_p(inner)

    run_ruby(BOOTSTRAP, inner, "--roles", "architect")

    refute system("git", "-C", @project, "show-ref", "--quiet", "refs/heads/maf/memory")
  end
end
