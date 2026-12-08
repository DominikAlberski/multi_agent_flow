# frozen_string_literal: true

module Maf
  module Flow
    # Options parses the command line and holds the settings of one run.
    class Options
      attr_accessor :project, :agents, :role_efforts
      attr_reader :removed, :models, :efforts, :hermes_dir, :list_roles, :sandbox

      # Each flag: the OptionParser arguments, and a block that runs in the
      # Options instance with the flag value.
      FLAGS = [
        [["--project DIR"], ->(v) { @project = v }],
        [["--agent SPEC", "HARNESS:ROLE[:MODEL]"], ->(v) { @agents << parse_agent(v) }],
        [["--remove SPEC", "HARNESS:ROLE"], ->(v) { @removed << parse_agent(v) }],
        [["--model PAIR", "ROLE=MODEL"], ->(v) { @models.store(*v.split("=", 2)) }],
        [["--effort PAIR", "ROLE=LEVEL"], ->(v) { @efforts.store(*v.split("=", 2)) }],
        [["--sandbox MODE", "off, auto, seatbelt, or bwrap"], ->(v) { @sandbox["mode"] = v }],
        [["--sandbox-scope SCOPE", "dispatch or all"], ->(v) { @sandbox["scope"] = v }],
        [["--hermes-dir DIR"], ->(v) { @hermes_dir = File.expand_path(v) }],
        [["--check"], ->(_) { @check = true }],
        [["--force"], ->(_) { @force = true }],
        [["--no-bootstrap"], ->(_) { @bootstrap = false }],
        [["--list-roles"], ->(_) { @list_roles = true }]
      ].freeze

      def initialize(argv)
        @argv, @agents, @removed, @models, @efforts = argv, [], [], {}, {}
        @role_efforts, @sandbox = {}, {}
        @check = @force = @list_roles = false
        @bootstrap = true
      end

      def check? = @check
      def force? = @force
      def bootstrap? = @bootstrap

      # The settings that a harness reads for its role file folder.
      def settings = { "hermes_dir" => @hermes_dir }.compact

      def parse
        parser.parse!(@argv)
        self
      end

      # Flags that take a value. maf uses them to tell flag values from agent specs.
      def value_flags
        parser.top.list.grep(OptionParser::Switch::RequiredArgument).flat_map(&:long)
      end

      def model_for(agent)
        model = agent[:model] || @models[agent[:role]] || agent[:saved_model] || Harness[agent[:harness]]&.default_model
        model_name(agent, model)
      end

      # An empty --effort ROLE= clears the level: the harness default applies.
      # A new model keeps the saved level only if the harness lists the level for it.
      def effort_for(agent)
        flag = effort_flag(agent)
        return (flag unless flag.empty?) if flag

        saved_effort(agent) || Models.default_effort(agent[:harness], @role_efforts[agent[:role]], model_for(agent))
      end

      private

      # --effort ROLE=LEVEL applies to the agents of this run. Without one of
      # the role, it applies to the saved agents of the role.
      def effort_flag(agent)
        role = agent[:role]
        @efforts[role] if run_agent?(agent) || @agents.none? { |a| a[:role] == role && run_agent?(a) }
      end

      def run_agent?(agent) = agent.key?(:model)

      def saved_effort(agent)
        saved = agent[:saved_effort]
        return saved unless saved && model_changed?(agent)

        saved if Models.efforts(agent[:harness], model_for(agent)).to_a.include?(saved)
      end

      def model_changed?(agent)
        chosen = agent[:model] || @models[agent[:role]]
        chosen && model_name(agent, chosen) != model_name(agent, agent[:saved_model])
      end

      def model_name(agent, model)
        harness = Harness[agent[:harness]]
        harness ? harness.model_name(model) : model
      end

      def parser
        OptionParser.new do |o|
          o.banner = "Usage: maf add|remove|update [HARNESS:ROLE ...] [options]"
          FLAGS.each { |args, set| o.on(*args) { |value| instance_exec(value, &set) } }
          o.on("-h", "--help") { puts o; exit 0 }
        end
      end

      def parse_agent(spec)
        harness, role, model = spec.split(":", 3)
        { harness: harness, role: role, model: model }
      end
    end
  end
end
