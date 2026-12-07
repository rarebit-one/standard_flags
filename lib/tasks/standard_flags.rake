namespace :flags do
  desc "List every declared flag with its current value, reason and source; ENVS=staging,production (or all) lists code defaults per environment"
  task list: :environment do
    envs = ENV["ENVS"].to_s.strip
    environments = if envs.empty? then nil
    elsif envs == "all" then :all
    else envs.split(",").map(&:strip).reject(&:empty?)
    end
    puts StandardFlags::Tooling::List.new(environments: environments).render
  end

  desc "List flags past their remove_by date, and stale runtime rules and memberships"
  task stale: :environment do
    puts StandardFlags::Tooling::Stale.new.render
  end

  desc "Show one flag (KEY=), or a cohort (KEY=cohort:<key>): declaration, value, pin and stored rule"
  task show: :environment do
    key = ENV["KEY"].to_s.strip
    abort "flags:show: KEY= is required" if key.empty?
    puts StandardFlags::Tooling::Show.new(key).render
  end

  # Break-glass changes from a console. Each needs REASON= (it is written to
  # the audit log), runs as StandardFlags::Actor.system("rake"), and prints
  # the outcome and the new revision. Pinned flags are refused.
  run_change = lambda do |task|
    outcome = StandardFlags::Tooling::Command.new(ENV).run(task)
    outcome.ok? ? puts(outcome.message) : abort(outcome.message)
  end

  desc "Set a flag's fallthrough value: KEY= VALUE= REASON="
  task(set: :environment) { run_change.call(:set) }

  desc "Ramp a flag's percentage: KEY= BPS= (0-10000) [VALUE=] REASON="
  task(ramp: :environment) { run_change.call(:ramp) }

  desc "Start a draft or paused rule: KEY= REASON="
  task(start: :environment) { run_change.call(:start) }

  desc "Pause a running rule (the code default serves): KEY= REASON="
  task(pause: :environment) { run_change.call(:pause) }

  desc "Stop a rule, serving one value to everyone: KEY= SERVE= REASON="
  task(stop: :environment) { run_change.call(:stop) }

  desc "Delete a flag's stored rule (it serves from code again): KEY= REASON= [EXPECTED_REVISION=] [DRY_RUN=1] [PURGE_MEMBERSHIP_HISTORY=1]"
  task(clear: :environment) { run_change.call(:clear) }

  namespace :members do
    desc "Add members to a flag or cohort (KEY=cohort:<key>): KEY= KEYS=a,b [UNIT=] [VALUE=] [EXPIRES_AT=] REASON="
    task(add: :environment) { run_change.call(:members_add) }

    desc "Remove members from a flag or cohort: KEY= KEYS=a,b [UNIT=] REASON="
    task(remove: :environment) { run_change.call(:members_remove) }
  end

  desc "Restore rules and memberships as they were at AT (from the audit log): AT= [KEYS=a,b,cohort:x] [APPLY=1] [ACTOR=name] REASON="
  task(restore: :environment) { run_change.call(:restore) }

  desc "Delete memberships removed or expired longer ago than config.membership_retention: REASON="
  task(purge: :environment) { run_change.call(:purge) }

  namespace :exposures do
    desc "Rebuild exposure counts from the exposure ledger: [KEYS=a,b] (every rule when omitted)"
    task reconcile: :environment do
      keys = ENV["KEYS"].to_s.split(",").map(&:strip).reject(&:empty?)
      changed = StandardFlags::Runtime.reconcile_exposures!(keys.empty? ? nil : keys)
      puts StandardFlags::Exposures.render_reconciled(changed)
    end

    desc "Delete exposures past config.exposure_retention (stopped rules only)"
    task purge: :environment do
      deleted = StandardFlags::Runtime.purge_exposures!
      puts StandardFlags::Exposures.render_purged(deleted)
    end
  end

  # Copies an existing exposure ledger (config.exposure_source) into its
  # flag's current epoch and prints the verification report. A dry run by
  # default: it reads and reports, taking no lock and writing nothing.
  # APPLY=1 copies, as StandardFlags::Actor.system("rake"), with REASON= in
  # its audit row. Exits 1 when the copy isn't verified.
  desc "Import exposures from config.exposure_source SOURCE=: [SINCE=<ISO 8601> (only rows newer)] [DRY_RUN=1 | APPLY=1 REASON=] [BATCH=1000]"
  task import_exposures: :environment do
    source = ENV["SOURCE"].to_s.strip
    abort "flags:import_exposures: SOURCE= is required" if source.empty?
    abort "flags:import_exposures: pass DRY_RUN=1 or APPLY=1, not both" if ENV["DRY_RUN"] == "1" && ENV["APPLY"] == "1"

    since = ENV["SINCE"].to_s.strip
    batch = ENV["BATCH"].to_s.strip
    report = begin
      StandardFlags::Exposures::Import.call(source, since: since.empty? ? nil : since, apply: ENV["APPLY"] == "1",
                                                    batch_size: batch.empty? ? StandardFlags::Exposures::Import::BATCH : Integer(batch, 10),
                                                    actor: StandardFlags::Actor.system("rake"), reason: ENV["REASON"])
    rescue ArgumentError, StandardFlags::Runtime::StoreError, StandardFlags::Exposures::Import::Changed,
           StandardFlags::Exposures::Import::PlanActive => e
      abort "flags:import_exposures: #{e.message}"
    end
    puts report.render
    exit 1 unless report.verified?
  end

  desc "Check flag references: fail on undeclared keys, warn on unreferenced flags"
  task refs: :environment do
    refs = StandardFlags::Tooling::Refs.new(root: Rails.root)
    result = refs.call
    puts refs.render(result)
    exit 1 if result.failed?
  end
end

namespace :standard_flags do
  desc "Write the flag manifest (config.manifest_path)"
  task manifest: :environment do
    path = Rails.root.join(StandardFlags.config.manifest_path)
    FileUtils.mkdir_p(path.dirname)
    File.write(path, StandardFlags::Tooling::Manifest.new.render)
    puts "Wrote #{path.relative_path_from(Rails.root)}"
  end

  namespace :manifest do
    # Exit 0 when the committed manifest matches the registry; 1 when it is
    # stale or missing; 2 when a wire the baseline told a client is gone
    # without a tombstone serving it, changed type, or a public audience
    # went private, or when a manifest (or a given BASE) can't be read.
    # Without BASE= the committed file is the baseline, with a warning;
    # BASE_OPTIONAL=1 lets a BASE file that doesn't exist skip the contract
    # checks; a directory or an unreadable file still fails.
    desc "Check the committed manifest against the registry: BASE=<base branch's manifest> [BASE_OPTIONAL=1]"
    task check: :environment do
      path = Rails.root.join(StandardFlags.config.manifest_path)
      committed = File.file?(path) ? File.binread(path).force_encoding(Encoding::UTF_8) : nil
      base_path = ENV["BASE"].to_s.strip
      base =
        if base_path.empty? then :committed
        elsif File.directory?(base_path) then StandardFlags::Tooling::ManifestCheck::Unavailable.new(reason: "BASE #{base_path} is a directory")
        elsif !File.exist?(base_path) then StandardFlags::Tooling::ManifestCheck::Unavailable.new(reason: "BASE #{base_path} does not exist", missing: true)
        else
          begin
            File.binread(base_path).force_encoding(Encoding::UTF_8)
          rescue SystemCallError => e
            StandardFlags::Tooling::ManifestCheck::Unavailable.new(reason: "BASE #{base_path} can't be read (#{e.class})")
          end
        end
      check = StandardFlags::Tooling::ManifestCheck.new(committed: committed, base: base, base_optional: ENV["BASE_OPTIONAL"] == "1")
      result = check.call
      relative = path.relative_path_from(Rails.root).to_s
      if result.ok?
        puts check.render(result, path: relative)
      else
        warn check.render(result, path: relative)
        exit result.exit_code
      end
    end
  end

  desc "Write Kotlin enums per audience from the manifest (config.kotlin_path, config.kotlin_package)"
  task kotlin: :environment do
    path = Rails.root.join(StandardFlags.config.kotlin_path)
    FileUtils.mkdir_p(path.dirname)
    # The existing file's entry names are kept, so shipped client code keeps
    # compiling against the same constants. Delete it to name everything afresh.
    previous = File.file?(path) ? File.read(path) : nil
    File.write(path, StandardFlags::Tooling::Kotlin.new(previous: previous).render)
    puts "Wrote #{path.relative_path_from(Rails.root)}"
  end

  desc "Write TypeScript Features types per audience (config.typescript_path)"
  task typescript: :environment do
    path = Rails.root.join(StandardFlags.config.typescript_path)
    FileUtils.mkdir_p(path.dirname)
    File.write(path, StandardFlags::Tooling::TypeScript.new.render)
    puts "Wrote #{path.relative_path_from(Rails.root)}"
  end
end
