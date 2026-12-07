require "rails/generators"
require "rails/generators/active_record"

module StandardFlags
  module Generators
    # `rails g standard_flags:migrations` writes the migrations for runtime
    # rules: one creating the runtime-rule tables (rules, cohorts,
    # memberships and the single-row state), one creating the compat stats
    # table (config.track_compat), one creating the exposure ledger
    # (experiments and `log_exposure:` flags), one adding the ledger's
    # first_exposed_at (when each unit was first seen), one adding
    # experiment columns (a rule description and its weight history) to the
    # rules table, and one creating the rollout plan runs table
    # (StandardFlags::Plans). Keys are UUIDs when the app generates UUID
    # primary keys.
    #
    # Each is skipped when a migration with the same name already exists, or
    # when its table already exists in the app's database (an app that
    # squashed or deleted the original migration), so running it again
    # after an upgrade adds only the new, additive one. `--no-check-tables`
    # skips the database check.
    class MigrationsGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration

      MIGRATION_NAME = "create_standard_flags_tables".freeze
      COMPAT_MIGRATION_NAME = "create_standard_flags_compat_stats".freeze
      EXPOSURES_MIGRATION_NAME = "create_standard_flags_exposures".freeze
      FIRST_SEEN_MIGRATION_NAME = "add_standard_flags_exposure_first_seen".freeze
      EXPERIMENT_MIGRATION_NAME = "add_standard_flags_experiment_columns".freeze
      PLAN_RUNS_MIGRATION_NAME = "create_standard_flags_plan_runs".freeze
      MIGRATION_NAMES = [ MIGRATION_NAME, COMPAT_MIGRATION_NAME, EXPOSURES_MIGRATION_NAME, FIRST_SEEN_MIGRATION_NAME,
                          EXPERIMENT_MIGRATION_NAME, PLAN_RUNS_MIGRATION_NAME ].freeze
      # The table each migration creates (the first of several, for the
      # runtime-rule tables).
      TABLES = { MIGRATION_NAME => "standard_flags_rules", COMPAT_MIGRATION_NAME => "standard_flags_compat_stats",
                 EXPOSURES_MIGRATION_NAME => "standard_flags_exposures",
                 PLAN_RUNS_MIGRATION_NAME => "standard_flags_plan_runs" }.freeze
      # A migration that adds a column, by the table and the column it adds.
      COLUMNS = { FIRST_SEEN_MIGRATION_NAME => %w[standard_flags_exposures first_exposed_at],
                  EXPERIMENT_MIGRATION_NAME => %w[standard_flags_rules weight_history] }.freeze

      class_option :check_tables, type: :boolean, default: true,
                                  desc: "Skip a migration whose table already exists in the database"

      # Whether `table` has `column` in the app's database; false when there
      # is no connection to ask (or no such table).
      def self.column_present?(table, column)
        ActiveRecord::Base.with_connection do |connection|
          connection.data_source_exists?(table) && connection.column_exists?(table, column)
        end
      rescue StandardError
        false
      end

      # Whether `table` exists in the app's database; false when there is no
      # connection to ask.
      def self.table_present?(table)
        ActiveRecord::Base.with_connection { |connection| connection.data_source_exists?(table) }
      rescue StandardError
        false
      end

      source_root File.expand_path("templates", __dir__)

      desc <<~DESC
        Writes the migration for StandardFlags runtime rules. Run
        bin/rails db:migrate, then set config.runtime_rules = true.
      DESC

      def create_migration_file
        MIGRATION_NAMES.each do |name|
          if self.class.migration_exists?(File.join(destination_root, db_migrate_path), name)
            say_status("skip", "#{name} already present, skipping", :yellow)
            next
          end
          if options[:check_tables] && present?(name)
            say_status("skip", "#{present_label(name)} already exists in the database, skipping #{name}", :yellow)
            next
          end

          migration_template "#{name}.rb.tt", File.join(db_migrate_path, "#{name}.rb")
        end
      end

      private

      def present?(name)
        table, column = COLUMNS[name]
        column ? self.class.column_present?(table, column) : self.class.table_present?(TABLES.fetch(name))
      end

      def present_label(name)
        table, column = COLUMNS[name]
        column ? "#{table}.#{column}" : TABLES.fetch(name)
      end

      def migration_version
        "[#{ActiveRecord::VERSION::MAJOR}.#{ActiveRecord::VERSION::MINOR}]"
      end

      def uuid?
        primary_key_type.to_s == "uuid"
      end

      def primary_key_type
        generators = ::Rails.application&.config&.generators
        generators&.options&.dig(:active_record, :primary_key_type)
      end

      # `, id: :uuid` when the app generates UUID keys.
      def table_options
        uuid? ? ", id: :uuid" : ""
      end

      def foreign_key_type
        uuid? ? ":uuid" : ":bigint"
      end
    end
  end
end
