# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.8.0] - 2026-12-13

### Upgrade notes

- **A custom runtime store** should start a created rule's `lock_version`
  at its current revision (`create_rule`; 0 only when there is none yet),
  as both bundled stores now do, and may add `created_rule?(key)` to its
  write transaction (whether this write's `create_rule` inserted the rule,
  rather than returning one a concurrent writer had just created). A store
  that keeps starting rules at 0 still works, with the 0.7.0 caveat that a
  revision read before a ClearRule can match the rule created after it.
  Without `created_rule?`, a concurrent writer's new rule takes
  `expected_revision: 0`. The new cases in
  `conformance/operations/write_path.json` check the revisions. A store
  that runs writes concurrently should read the starting revision after the
  rule's row is in place, not before: a clear of the same key that commits
  in between is then seen (the ActiveRecord store reads it in a statement
  after its insert).
- **`MemoryStore#put_rule`** starts a rule it creates one above the store's
  revision, like a rule an operation creates, rather than at 0, so
  `expected_revision: 0` no longer matches it. A spec that set up a rule
  with `put_rule` and then wrote with `expected_revision: 0` should read the
  rule's revision instead.
- **Known limit: `standard_flags_rules.lock_version` is a 32-bit integer**
  and the store's revision is 64-bit. A new rule now starts at the store's
  revision, so a store whose revision passes 2,147,483,647 (rolled-back
  writes and purges use numbers too) can no longer create rules. Realistic
  write rates are far below that. No migration ships for it; a host that
  needs the headroom can change the column to `bigint`.
- **New rules' revisions are no longer small.** A rule created by a write
  starts at the store's revision, so its first `revision` is the store's
  revision plus one rather than 1. Existing rules and rows are untouched (no
  migration). Code that reads a rule's revision and passes it back as
  `expected_revision` is unaffected; code that expected a new rule's first
  revision to be 1 should read it from the Result instead.

### Changed

- **`expected_revision: 0` means "no stored rule".** It lets a write go
  ahead only when that write creates the flag's rule; once a rule exists,
  0 never matches it. That was already how a new rule (then at revision 0)
  was checked; it now holds whatever revision the new rule starts at, and
  a write that finds a rule a concurrent writer has just created checks
  against that rule's revision. ImportExperiment's "no stored rule yet"
  check uses the same test.

### Fixed

- **Revisions never repeat across a clear.** A rule created after
  ClearRule starts its revisions at the store's revision, above every one
  the cleared rule had, so an `expected_revision` read before the clear is
  refused (`:stale_revision`) instead of matching the new rule. This
  removes the 0.7.0 caveat "Revisions start again after a clear".

## [0.7.0] - 2026-12-08

### Upgrade notes

- **One new, additive migration** for rollout plans:
  `bin/rails g standard_flags:migrations` adds only
  `create_standard_flags_plan_runs` (the runs and the tick's lease table)
  to an app that has the others. Apps that don't use plans need not run it;
  nothing reads the tables until a plan operation or the tick runs, or a
  plan is declared.
- `StandardFlags::Events.auditable` gains six `standard_flags.plan.*`
  events, and `StandardFlags::MCP.tools` gains six plan tools; a host that
  registers every tool, or subscribes standard_audit to every event, picks
  them up. `list_plans` answers empty lists without a query when no plan is
  declared.
- With a plan declared in `config/flags.rb`, `StandardFlags::HealthCheck`'s
  row also carries plan warnings (halted, stuck or unticked plans).
- An app that declares no plan and sets no `config.plan_store` never
  touches a plan store, so a custom `config.runtime_store` works as before.
  An app with its own runtime store that declares plans should set
  `config.plan_store` to a store its processes share: by default its runs
  live in memory, per process.
- `StandardFlags::Events.auditable` also gains
  `standard_flags.flag.cleared`, and `StandardFlags::MCP.tools` gains
  `clear_rule` (ClearRule, below).
- **A custom runtime store** whose write transaction lacks `delete_rule`
  (and `count_removed_members`) can't take ClearRule, which says so; add
  them (and `Store#exposures_by_epoch`, for the ledger) to support it. The
  gem's ActiveRecord and memory stores have all three.
- `AuditTrail#rule_states` returns `AuditTrail::CLEARED` (the Symbol
  `:cleared`) for a flag cleared by then and not created again, and reads
  the audit log's `event_type` alongside its metadata.
- **For a clear, `after` is nil.** A `config.validate_write` hook sees
  `Change#after` and `Change#status` as nil for ClearRule
  (`standard_flags.flag.cleared`), and the event payload's `after` and
  `revision` are nil too. A hook or a `change.standard_flags` subscriber
  that reads them unguarded raises on a clear (and a raising hook refuses
  it).
- **Revisions start again after a clear.** The next write creates a new
  rule from revision 0, so an `expected_revision` read before a clear can
  match the new rule. Read the flag again after a clear.

### Added

- **Rollout plans** (`StandardFlags::Plans`). A template declared in
  `config/flags.rb` (`plan :name, stages:, bake:, min_sample:, sample:,
  guards:, on_halt:, target:`) and a run in `standard_flags_plan_runs`
  ramp one target through stages. Stages are validated so that steps are
  capped at 50% until the final jump: any stage above 5,000 bps must be
  10,000. A run keeps the template's stages, bake and min_sample as they
  were at start, so editing the template changes new runs only.
- **Targets:** a flag's runtime rule, ramped through the audited `Ramp`,
  `Start` and `Pause` operations, or an app record declared with
  `plan_target :name, find:`. A record answers `current_bps`,
  `apply_bps!(bps, actor:)`, `halt!(actor:)`, `salt` and `population`, and
  its writes run inside the plan operation's transaction.
- **Operations** `StartPlan`, `AdvancePlan`, `HaltPlan`, `ResumePlan` and
  `CancelPlan` (`Operations::PLANS`).
  - Each authorises `flags:ramp` on `plan:<name>` and on the target (the
    flag key, or `<type>:<key>` for a record), and checks
    `expected_revision`.
  - Each writes one `standard_flags.plan.*` audit row per transition, with
    the run's state before and after and the evidence the tick acted on
    (counts only).
  - StartPlan never ramps a target down, refuses while another plan is
    running on the target, supersedes a halted one, and refuses a flag
    whose fallthrough value already serves the rollout value (ResumePlan
    refuses that too). A running experiment with weights and no percentage
    splits every unit, so it reads as 10,000 bps and is never ramped down
    to a first stage.
  - AdvancePlan and ResumePlan refuse (`:target_drift`) a target changed
    outside the plan.
  - A flag target's `Ramp` and `Start` expect the rule revision the plan
    operation's checks read, so a change landing between the check and the
    write (an operator's `Pause`) is never undone: the operation refuses
    with `:target_drift`, and the tick holds the plan for drift. A rule
    someone else already left running at the stage (a Restart or Start that
    committed after the read) lets the plan carry on, on its current epoch.
  - A pause the target refuses still halts the plan, as a hold, and is
    reported.
  - CancelPlan ends a running or halted plan and leaves its target as it is.
- **`StandardFlags::Plans.tick!` and `StandardFlags::PlanTickJob`**, which
  the app schedules (SolidQueue recurring, say).
  - It is single-flight under a lease row taken and given back by single
    statements, so it holds behind transaction-mode poolers. Repeated skips
    and a tick outliving its lease are reported.
  - A target paused, stopped or ramped outside the plan, or a flag whose
    fallthrough value was set to the rollout value, holds the plan (cause
    `drift`) instead of being undone. Weights, conditions, cohorts,
    members and a `Ramp` of the value alone are not watched (see the
    README).
  - Guards are checked on every tick: a trip halts for harm at once.
  - A stage advances once it has baked, reached `min_sample:` and passed its
    guards. A stage still thin after twice its bake halts.
  - By default harm pauses the target, and a thin sample or a sample ratio
    mismatch holds it. A halted plan never resumes by itself.
  - Each run keeps a light heartbeat (`last_checked_at`, `last_error`) that
    never moves its revision.
  - A plan removed from the code, a record that is gone, and a refused
    transition are each reported once per process.
- **Sequential guards**, valid under the tick's continuous monitoring.
  They are harm-only mixture likelihood ratio tests at α = 0.05: an
  e-value, halting at 1/α by Ville's inequality.
  - `SequentialGuard` (`{ name:, counts:, max_rate: }`) tests one rate
    against a ceiling, with an exact Beta-mixture closed form.
  - `TwoArmGuard` (`{ name:, counts:, max_increase: }`, counts per arm)
    tests the absolute difference against a control arm, with the
    normal-mixture SPRT. Its variance is the larger of the null-constrained
    (Farrington–Manning) and unconstrained estimates, so false halts stay
    below α with arms as unequal as 99 to 1; it is :thin below 30 trials
    per arm (`min_trials:`) or 10 events across both (`min_events:`).
  - A Hash with `counts:` and `max_rate:` builds a `SequentialGuard`; add
    `test: :threshold` for a plain threshold. `max_rate:` must be above 0
    and below 1, and `max_rate:` × `prior_strength:` at least 1e-6.
    `test: :sequential` on a `value:` guard raises.
  - α is per guard, per stage: the README gives the bound for a whole plan,
    and why events must be counted among the counted trials.
  - `ThresholdGuard` remains for non-count metrics (`{ name:, value:, max: }`)
    or, with `test: :threshold`, for a rate looked at plainly. Its verdicts
    say `sequential: false`.
  - Verdicts carry `statistic: { e_value:, boundary: }`.
  - In seeded simulation (5,000 runs, no harm) the one-sample guard halted
    1.9% of plans over 100 looks and the two-arm guard at most 2.6%
    over 300 looks at any split from 1/99 to 99/1, against 93% for a
    threshold.
- **The split check:** a per-stage sample ratio mismatch test the tick adds
  for a plan on a `log_exposure:` flag (`srm: false` turns it off).
  - It counts the units whose first exposure in the epoch came during the
    stage (the ledger's `first_exposed_at`, through the store's
    `first_seen_counts`), from `Exposures.settle` seconds (the rules
    refresh interval plus a minute) after it began, by the value they were
    served, and tests the rollout's share against the stage's percentage
    with a two-sided Beta-binomial mixture at α = 0.001. Units seen
    earlier are left out, whenever they return; rows from before the
    first-seen migration have no first exposure and aren't counted.
  - A mismatch holds the plan.
  - A rule with variant weights isn't tested (the check passes and says
    why): its percentage serves the weights' pick, not the rollout value,
    so the served value doesn't tell the two sides apart. Nor is a flag
    whose units outside the percentage are served the rollout value too
    (its fallthrough value, or a `default:` or `platform_default:` equal to
    it), which would read them all as hits.
  - A plan without one says why in its transitions' evidence
    (`split_check:`), as does one whose store keeps no first exposures.
  - It decides on the exact counts, but shows them through
    `config.count_filter`: when a cell is suppressed, its verdict keeps the
    status, e-value and boundary and leaves the counts and percentages out
    of the evidence, `halt_reason`, health warnings, `list_plans` and the
    `Plans::Halted` report.
- **The guard interface:** any object with `name` and `check(stage)`
  returning a `Plans::Verdict` (`:pass`, `:trip`, `:thin` or `:srm`, with
  its counts) can be a guard.
- **Alerts:** a halt publishes `plan_halted.standard_flags`, which the
  Logger subscriber logs as a warning. A halt no person asked for, or a
  refused pause, is also reported as `StandardFlags::Plans::Halted` through
  `config.error_reporter` / Rails.error.
  `plan_tick.standard_flags` counts each tick's actions.
- **Exposure purges spare plan targets:** a stopped flag that a running or
  halted plan targets keeps its exposures until the plan ends.
- **Restart, Start, Restore and the exposure import spare plan targets
  too:** `Restart(fresh: true)` is refused (`:plan_active`, naming the
  plan) while a running or halted plan targets the flag, since a new salt
  would reshuffle the plan's units mid-plan. `Start`, a same-epoch
  `Restart` and a restore setting the flag running are refused while a
  halted plan targets it, since a halted plan checks no guards (use
  `ResumePlan`, or `CancelPlan` first); the plan's own steps pass by the
  run they drive. A `Start` or same-epoch restart under a running plan
  goes through. `Restore` skips plan targets with a note, and
  `flags:import_exposures APPLY=1` is refused on one
  (`Exposures::Import::PlanActive`; a dry run names the plan), since
  imported rows exposed during the stage would count as its evidence.
- **Plan health warnings** (`Plans.health_warnings`) cover halted plans,
  running plans with a tick error, and running plans not ticked for 30
  minutes. They appear on `StandardFlags::HealthCheck` when plans are
  declared, and on `StandardFlags::PlanHealthCheck`, an optional row of
  their own.
- **MCP tools** `list_plans`, `start_plan`, `advance_plan`, `halt_plan`,
  `resume_plan` and `cancel_plan`.
- **`config.plan_store`**, for a store other than the default: the
  ActiveRecord one when runtime rules live in the ActiveRecord store, else
  a `Plans::MemoryStore` per runtime store.
- **`Operations::ClearRule`** deletes a flag's stored rule, so the flag
  serves from code again: until now a rule could be paused or stopped but
  never removed, so "no runtime rule" couldn't be restored once one had
  been written.
  - It takes the rule row's lock, as every rule write does. It refuses a
    flag with no stored rule; a flag a running or halted plan targets
    (`:plan_active`); a rule with exposures in any epoch (stop it instead,
    or purge them once stopped); a rule with live members (expired ones
    included); and a rule with removed members, unless
    `purge_membership_history: true` deletes that history in the same
    write (counts audited; a Restore to before the clear then can't put
    those members back).
  - Audited as `standard_flags.flag.cleared`: the whole rule in `before`,
    weight history included, `after: nil`, `cleared_revision` and
    `removed_members`.
  - `dry_run: true` makes every check under the same lock and changes
    nothing.
  - MCP tool `clear_rule`, which requires `expected_revision` and takes
    `dry_run` and `purge_membership_history`, and the rake task
    `flags:clear KEY= REASON= [EXPECTED_REVISION=] [DRY_RUN=1]
    [PURGE_MEMBERSHIP_HISTORY=1]`.
  - It also clears the leftover rule of a key the registry tombstones or
    no longer declares (the orphans `flags:stale` reports), which every
    other operation still refuses (`Base.tombstone_ok` /
    `Base.undeclared_ok`).
- **Restore understands a cleared rule.** A clear ends a rule's audit
  history, so rows from before it never outrank a rule created again
  (whose revisions start from 0). Restoring to a time after the clear
  clears a rule created since (through ClearRule); restoring to a time
  before it creates the rule again from that time's state, with its salt,
  in exposure epoch 1 (without its weight history, which describes purged
  exposures). A dry run checks a planned clear with ClearRule's own dry run
  and notes "would be refused: …"; an entry notes a later clear that
  deleted removed memberships (members at T can't come back).
- **Restore puts a rule's description back** (on a store with the
  experiment columns); it was left as it was before.

### Fixed

- **`count_exposures` no longer quotes the driver's message** in its
  `StoreError` (ActiveRecord store). The exposure readouts and sample ratio
  checks read through it, and a database error's text can name tables,
  bound values or connection details; the error now carries only its class,
  as the store's other reads do. (ClearRule's new `exposures_by_epoch` read
  does the same.)

## [0.6.0] - 2026-12-07

### Upgrade notes

- **The new behaviour is opt-in.** Sticky experiments (`sticky:`),
  `log_exposure: true`, `config.count_filter`, the experiment operations
  and the import tooling only act when used. An app with no experiment
  flag and no `log_exposure:` flag sees no change from 0.5.0, apart from
  the missing unit key case below. The new migrations are needed only for
  experiments and exposure logging; without them, the runtime status (and
  so the health check) warns when a declared flag logs exposures but the
  store keeps no ledger.
- **Run the migrations generator and migrate.** `bin/rails g
  standard_flags:migrations` now adds a third, additive migration:
  `standard_flags_exposures`, plus `exposure_epoch` and `exposure_counts`
  on `standard_flags_rules`. Until it runs, experiments serve exactly as
  in 0.5.0 (hashed on every read, nothing recorded), rules still load, and
  the health check warns if any flag logs exposures.
- **Once migrated, running experiments start recording exposures and
  become sticky.** Asking for a variant (`variant`, `evaluate`, `on?`,
  `mode`, the guards, the OpenFeature provider) claims the unit's exposure:
  two extra statements the first time per unit (a lock on the rule row,
  then the claim), and one indexed read per unit per unit of work while an
  experiment or `log_exposure:` flag has a running rule. Declare `sticky: false` on an experiment to keep re-hashing.
- **A missing unit key on a split that gives one value all 10,000** (and
  no segments) now serves that value (`SPLIT`, rule `variants`) instead of
  the fallthrough or code default with `TARGETING_KEY_MISSING`.
- `StandardFlags::Evaluation` gains a member, `exposure`, so
  `Evaluation#to_h` and the sampled `evaluate.standard_flags` payload carry
  `exposure:` (nil unless asking recorded one). Code that builds an
  Evaluation with `new` needs no change: `exposure` defaults to nil.
- **Two more additive migrations.** `add_standard_flags_exposure_first_seen`
  adds `first_exposed_at` to the exposure ledger (written once with the
  row, never moved by a change of value), with a concurrent index on
  `(rule_id, epoch, first_exposed_at)`. `add_standard_flags_experiment_columns`
  adds `description` and `weight_history` to `standard_flags_rules`. The
  generator skips each when its column exists. Without the second, rules
  load and experiments run, but SetDescription is refused, no weight history
  is kept and sample ratio checks report `unknown_weights`.
- **Rule audit states** (`audit_state`, so audit rows, events and the MCP
  `rule` object) gain `exposure_epoch` and `description`.
- **An exposed experiment's variant set is fixed for its epoch.**
  `SetVariants` is refused once the current epoch has exposures; change
  the split with `SetWeights`, or start a new epoch with
  `Restart(fresh: true, weights:)`. `Restart(fresh: true)` is refused for
  a flag that declares `bucketing:` (its salt is in code); remove the
  declaration first to re-roll it.
- **Redaction:** `OFREP::Request` and `Operations::Restore::Plan` no longer
  print unit keys through `inspect`, `to_s` or `pp`. Code or logs that
  relied on that output see a targeting-key flag and key counts instead.

### Added

- **The exposure ledger.** `standard_flags_exposures` records each unit a
  running rule's split exposed: rule, epoch, unit, unit key, value and
  `exposed_at`, unique on (rule, epoch, unit key). The rule row keeps
  `exposure_epoch` and the derived `exposure_counts`
  (`{ "epoch" => { value => units } }`).
- **Sticky experiments.** An experiment reads the unit's exposure in the
  rule's current epoch before hashing, and serves the recorded variant, so
  weight changes and ramps never move an exposed unit. `sticky: false`
  opts out.
- **First-writer-wins claims.** The rule row is locked first, so claimers
  on one rule queue instead of deadlocking and the counts stay exact; then
  one statement inserts the unit's rows in unit key order (`ON CONFLICT DO
  NOTHING`) and bumps the rule's counts, in a savepoint inside a host
  transaction. A loser reads the winner's value back and serves it.
- **`Evaluation#exposure`** (`:fresh`, `:existing` or nil) and
  `Evaluation#fresh?`, for funnel stamping. Claims are memoised per unit
  of work; a second ask in it reports `:existing`. A claim the host
  transaction (or a savepoint around it) rolls back is forgotten with it
  (the unit of work's memo is dropped), so the next ask claims again.
  Memoised answers stay in step per unit: recording, replacing or adopting
  a unit's row drops every memoised answer for that rule and unit, in any
  context, and a failed claim makes every context of the unit serve the
  fail value for the rest of the unit of work.
- **`StandardFlags.variants(key, for: units)`** and
  **`StandardFlags.evaluations`**: many units of one flag in at most four
  queries (memberships when needed, exposures, a rule lock and one claim).
  Items may be records, keys, Contexts or Hashes of actors; contexts of one
  unit served different values are recorded in order, each transition kept
  (a value recurring after another is recorded again).
- **`log_exposure: true`** on `flag` and `mode`: records the units a
  running rule's percentage or weights decide (inside and outside the
  percentage) with the value served. Experiments, sticky or not, record
  only units inside the percentage. Never sticky: a unit's row changes
  only when its value does.
- **`Reader.new(registry, context, expose: false)`**, and `Reader#peek` is
  now its own method that never records.
- **`flags:exposures:reconcile [KEYS=]`** rebuilds exposure counts from
  the ledger. **`flags:exposures:purge`** and `PurgeJob` delete exposures
  past **`config.exposure_retention`** (nil by default, seconds, or
  `call(key)`), stopped rules only: never a running or paused rule's.
- **The `log_exposure` RSpec matcher**:
  `expect { ... }.to log_exposure(:home_hero, value: "savings").times(1)`.
- Events `exposure.standard_flags` (key, unit, value, epoch; never the
  unit key), `exposures_reconciled.standard_flags` and
  `exposures_purged.standard_flags`.
- Store interface: `exposures?`, `exposures`, `claim_exposures`,
  `exposure_counts`, `reconcile_exposures` and `purge_exposures`, all
  optional. A store without them (`exposures?` false) keeps the 0.5.0
  behaviour. `MemoryStore` keeps a ledger, with `put_exposure` and
  `exposure_rows` for specs.
- Conformance: `runtime/exposures.json` (21 cases), with fixture schema
  support for `exposures`, `read`, `expected.exposure`,
  `expected_exposures`, a rule's `exposure_epoch`, and the `sticky` and
  `log_exposure` flag attributes.

- **Experiment operations:** `SetWeights` (`flags:ramp`) changes an
  experiment's split keeping its variant set, never moving a sticky
  experiment's exposed unit (a `sticky: false` one warns);
  `Restart(fresh:, weights:)` restarts a paused or stopped rule, keeping the
  exposure epoch, or with `fresh: true` starting a new epoch and salt (and
  with `weights:`, a new split). `fresh: true` is refused for a flag that
  declares `bucketing:`; a same-epoch restart is refused after a purge
  deleted units exposed under weights that have since changed.
  `SetDescription`. Events `standard_flags.flag.weights_set`, `.restarted`
  (with `fresh` and `epoch`) and `.described`. `Stop`/`Start` keep the
  epoch.
- **Weight history:** every change of weights or epoch records a period
  (epoch, since, weights) on the rule; weights that predate the history
  are recorded as an untested period at their first change, and a purge of
  the current epoch leaves a mark. It is read by operations and readouts,
  not by every process's rule refresh.
- **Readout hooks:** `StandardFlags::Exposures.for(key, epoch:)` (an
  ActiveRecord relation to join to a funnel), `counts(key, epoch:, since:,
  before:)` (exact per-window counts from the ledger, the seam for
  per-stage checks), `exposed_values(unit:, unit_key:)` (for funnel
  stamping) and `srm(key, epoch:)`.
- **Sample ratio checks:** `StandardFlags::SRM.test`, a χ² goodness-of-fit
  test per weight period, mismatch at p < 0.001, thin below
  `config.srm_minimum` (100) or 5 expected per variant;
  `conformance/srm.json` (13 cases, suite `srm`). Each period counts units
  by first exposure from `Exposures.settle` seconds after its weights
  changed (refresh interval plus a minute), so old rules still serving
  after a change don't raise a false alarm. Periods whose weights aren't
  known report `unknown_weights`; a `sticky: false` flag's periods report
  `untestable` once its weights change, and a `log_exposure:` flag's always
  do (its ledger also holds the units outside its split).
- **`config.count_filter`** (`call(counts, key:)`): small-cell suppression
  applied wherever the gem shows exposure counts (MCP experiment tools, the
  admin experiment page, `flags:exposures:reconcile`). Every table on one
  surface is filtered together (`Exposures.filter_tables`), so a value
  suppressed in one is suppressed in all and no subtraction gives it back;
  totals and test statistics are then hidden, and a status the counts alone
  give shows as `suppressed`.
- **MCP tools** `experiment_status` (`detail: true` adds the per-period
  check), `experiment_srm`, `set_weights` and `restart`, with TypeScript types (`ExperimentStatus`, `ExperimentSrm`,
  `ExposureCounts`); `FlagRule` gains `exposure_epoch` and `description`.
- **Admin generator:** an experiment page (`experiment.tsx`, `GET
  /:id/experiment`) with weights, weight history, filtered counts, the
  sample ratio check and forms for SetWeights and Restart.
- Store interface: `exposure_scope`, `count_exposures`, `weight_history`,
  `first_seen_counts` (optional; nil without first exposures) and
  `experiment_columns?` (optional; false keeps no history).
- **Experiment import.** `Operations::ImportExperiment` creates the rule of
  an experiment that ran elsewhere: hash version 1 with the old salt (the
  flag must declare `bucketing: { version: 1, salt: }` with it), the given
  status, whole-percent weights × 100, an optional stop value, exposure
  epoch 1, and the weight history it served (`since:` and `history:`), so
  sample ratio checks test each period against its own weights. Audited as
  `standard_flags.flag.imported`.
- **`flags:import_exposures SOURCE= [SINCE=] [DRY_RUN=1 | APPLY=1
  REASON=] [BATCH=]`** (`Exposures::Import`) copies an app's existing
  ledger, named with `config.exposure_source` (an ActiveRecord relation
  read in batches, or any Enumerable of rows), into the flag's current
  epoch. The source is read and staged with no lock held. A dry run (the
  default) then only reads the ledger: no lock, nothing written. `APPLY=1`
  takes the rule row's lock, checks the rule hasn't changed meanwhile, and
  in one transaction runs batched `INSERT … ON CONFLICT DO NOTHING`
  (exposed_at kept as exposed_at and first_exposed_at), writes the audit
  row `standard_flags.flag.exposures_imported` (totals and digests, no unit
  keys), and recounts if it inserted anything; `exposures_imported.standard_flags`
  follows the commit. `SINCE=` copies only newer rows. Rows a retention
  purge deleted, or dated in the future, are rejected. It prints a
  verification report with no unit key: rows inserted (or that would be),
  present, conflicting, duplicated and rejected; counts per value of the
  source and of the ledger's rows for the same units, through
  `count_filter`, which also hides the totals and listings when it
  suppresses a cell; a SHA-256 of each side over the sorted rows; and the
  rows whose value isn't what a plain split's buckets assign under the
  weights at their exposed_at. Exits 1 unless the digests match with
  nothing rejected.
- Store interface: `import_exposures(rule_id:, epoch:, unit:, dry_run:)`
  (optional), in both stores; `Rule#purged_before`.

### Changed

- Restore notes, and keeps, an exposure epoch moved by a fresh restart, and
  an exposed experiment's variant set. Its write checks the variant set
  again under the rule's lock, so a unit first exposed after the plan (a
  claim never moves `lock_version`) fails that target rather than losing
  its variant.
- A non-fresh `Restart` of a sticky experiment whose epoch was purged is
  also refused when its percentage is below one that served in the epoch:
  re-hashed units outside it would lose their variant. A change of a sticky
  experiment's percentage (outside draft) leaves a mark in the weight
  history (`percentage_bps`, `previous_bps`; not a period) for this check.
- The admin generator's experiment page keys its forms on the rule's
  revision, so after a successful change they send the new
  `expected_revision` instead of failing as stale.
- `SetVariants` is refused for an experiment whose current epoch has
  exposures: change its weights with `SetWeights`, or start a new epoch
  with `Restart(fresh: true, weights:)`.
- The prepared-statements-off health warning names exposure lookups too.
- Payload and OFREP builds (`StandardFlags.payload`, `Delivery`) read
  through `Reader.new(..., expose: false)`, so building a client's flags
  never records an exposure.
- `OFREP::Request` and `Operations::Restore::Plan` no longer print unit
  keys through `inspect`, `to_s` or `pp`: the request shows whether it has
  a targeting key, and the plan counts the keys it would remove and add.

## [0.5.0] - 2026-12-07

### Upgrade notes

- **Potentially breaking for stored hash version 1 rules.** A stored rule
  whose flag declares `bucketing: { version: 1 }` and that has both a
  percentage and variant weights now fails its flag with `PARSE_ERROR`
  (version 1 reads one bucket for both decisions, so its variant pick was
  biased). Run `flags:stale` before deploying: it lists any such rule. To
  repair one: `Pause`, `SetVariants` with `{}`, `Ramp` with `bps:` and
  `value:`, then `Start`. Version 2 rules are unaffected.
- **For client-library maintainers:** manifest version 2 gains two
  optional flag members, `platform_default` and `apply_at`, present only
  when a flag declares them. The gem's reader ignores unknown members, but
  a check that validates against the 0.4.0 `manifest.schema.json` refuses
  a manifest using them; update schema copies first. OFREP success entries
  for a flag with `apply_at:` carry `"metadata": { "applyAt": ... }`, and
  the conformance suite adds `wire/delivery_metadata.json` and
  `runtime/code_rules.json`.
- **New opt-in hooks, all off by default:** `config.validate_write`
  (value-aware write policy, new failure code `:refused`),
  `config.rule_filter` (drop stored rules that break policy at load),
  `config.synchronous_audit` (audit rows inside the flag transaction on an
  async standard_audit 0.12.0+), `static_rule` (rules in code, new failure
  code `:static_rule`), `platform_default:`, `apply_at:` and
  `env_legacy_until:`. With none of them used, evaluation, wire output and
  ETags are unchanged.

### Added

- **`Bucket.sql_v1`**, the Postgres twin of `Bucket.v1`, and **`Bucket.sql`**
  (`version:`, `column:`, `decision:`), which picks either twin.
- **`Bucket.sql_predicate(version:, column:, decision: "rollout")`**: the
  percentage test as a `WHERE` fragment (`(<bucket>) < :bps`; bind `:salt`
  and `:bps`), so counting eligible rows and serving use one expression. A
  NULL or blank column never matches.
- **`Bucket.layout(bucket, weights, order)`**: the variant pick as a pure
  function. Runtime rules now pick variants through it (no change in what
  they serve). It raises `ArgumentError` on a bucket out of range, weights
  that don't sum to 10,000, negative weights, or values missing from
  `order`.
- **Conformance.** `bucket_vectors.json` gains v1 and v2 vectors for
  UUID- and E.164-shaped synthetic keys and key-shaped salts, and
  whitespace-only keys. The new `bucket_layouts.json` (suite
  `bucket_layouts`, in the fixture schema) pins variant layouts: whole
  percentages as basis points, three-way splits, empty arms and boundaries.
  `runtime/rules.json` and `operations/write_path.json` cover the hash
  version 1 rule below. The Postgres job checks `sql_v1` against `v1` for
  every v1 vector, and `sql_predicate` against Ruby for both versions.
- **Write policy.** `config.validate_write = ->(change) { ... }` runs inside
  every write's transaction (every operation, and each of Restore's
  writes), after the change is made and before its audit row, with a
  `StandardFlags::Operations::Change`: the operation, event, flag or
  cohort, definition, actor, reason, the state before and after (as in the
  audit row), details (member counts, `started:`, ...), and `values`, every
  value the rule can serve after the change (including the `"on"` an on/off
  flag's percentage serves without a rollout value). Return nil, true or
  `[]` to allow; false, a message or an Array of messages to refuse. Any
  other answer refuses and is reported once as a malformed verdict. A
  refusal, or a hook that raises (also reported), rolls the write back with
  no audit row and no event and fails it with the new code `:refused`. It
  gates Restore's writes too (`change.operation == "restore"` lets them
  through). Off (nil) by default.
- **Policy on stored rules.** `config.rule_filter = ->(rule, definition) { ... }`
  checks each stored rule as the rules load. Only nil or true keeps it;
  false, a message, or any other (malformed, reported once) answer drops
  it: its flag serves as if no rule were stored, it is listed in
  `Diagnostics.report[:runtime][:dropped]` (the flag's `rule_status` is
  `"dropped"`; the MCP tools' rule summaries carry `dropped:`, and
  `flags:show` and `flags:stale` say so), the health check warns, and
  `rule_dropped.standard_flags` is emitted once per flag and reason. A
  filter that raises is reported once and drops the rule, except for a kill
  switch, whose stored rule is kept (fail open) with a health warning.
  Writes are not filtered. Off (nil) by default.
- **`Restore` takes `actor:`**, recorded on each restored row instead of
  `Actor.system("restore")` (still the default). A named actor goes through
  `config.authorize` (`flags:write` per target). `flags:restore ACTOR=name`
  records `Actor.system("restore:name")`.
- **`config.synchronous_audit`.** With standard_audit writing rows from a job
  (`config.async`), writes the gem's own audit rows inside the flag change's
  transaction through `StandardAudit.batch`, so the row commits or rolls
  back with the change. It also lets a fail-closed reveal confirm its row
  while standard_audit is async. Needs standard_audit 0.12.0 or later; on an
  older one the rows go to the job as before, reported once. Off by
  default.
- **`env_legacy_until:`** on any flag with legacy `env:` names: the date a
  planned rename is due. Until then (UTC) a legacy name in use is listed
  in `Diagnostics.report[:legacy_env_vars]` with `planned: true` and
  `planned_until:`, raises no health warning, and `legacy_env.standard_flags`
  carries `planned_until` (the Logger line is info, "planned for rename").
  After it, the deprecation warning returns, marked overdue, and a running
  process logs the deprecation once more. The date is compared in UTC
  everywhere, Diagnostics included.
- **`flags:list ENVS=staging,production`** (or `ENVS=all`): each flag's code
  default per environment, where `forbidden_in:` applies the off value
  marked `(forbidden)`
  (`Tooling::List.new(environments:)`, `Tooling::List.environments`).
- **Legacy equivalence tables.** `expect_legacy_equivalence(key, var:,
  values:, environments:) { |value, env| old_reader }` in
  `standard_flags/rspec`, and `StandardFlags::Testing::LegacyEquivalence`
  outside RSpec: the old reader beside the flag for every value in every
  environment, failing with the table when any row differs.
- **Rules in code.** `static_rule :key, status:, percentage_bps:,
  rollout_value:, variant_weights:, fallthrough_value:, stop_value:,
  platforms:, versions:, builds:, segments:, precedence:` in config/flags.rb
  (`StandardFlags::StaticRule`, `Registry#static_rule`). A static rule is
  evaluated exactly as a stored rule, in the same place in the chain,
  validated at boot as `Start` validates a stored one, and needs no
  database: it serves with runtime rules off and before the store has ever
  loaded. Its salt is the flag's `bucketing:` salt, else the flag key.
  `precedence: :over` (the default) always decides, refuses writes to the
  flag with the new code `:static_rule` (except `Pause`, `Stop` and
  `RemoveMembers`, which clear a leftover stored rule down), makes Restore
  skip it, and warns in the health check about a hidden stored rule that is
  running, stopped or holds members. `precedence: :under` yields to a
  running or stopped stored rule, so operations can override it and `Pause`
  hands back; the stored rule is created with the static rule's salt and
  hash version, so taking over at the same percentage moves no unit.
  `Diagnostics.report[:static]` lists them (runtime rules on or off);
  `flags:list` marks them `(static)`, the MCP tools carry `static:` and
  source `static_rule`, `flags:list ENVS=` and the legacy equivalence table
  include them, and `with_rule` / `with_members` raise on an `:over` one.
  No more subclassing the store to add rules from code.
- **`platform_default:`** on exposed flags: `{ platform => value }` or
  `{ platform => { env_name => value } }`, the code default for a client on
  that platform (an environment it doesn't list falls back to `default:`).
  Used wherever the code default is, including a running rule that serves
  nothing. Checked against `config.client_platforms` (never `unknown`) and
  `forbidden_in:`. In the manifest as `platform_default` when declared;
  `get_flag`'s `default` and `flags:list ENVS=` show it.
- **`apply_at:`** (`:live` or `:launch`) on exposed flags: when a client
  should apply a value. OFREP success entries carry
  `"metadata": { "applyAt": ... }`; the manifest has `"apply_at"`; the
  OpenFeature provider's `flag_metadata` has `"apply_at"`. Flags without it
  are unchanged on the wire.
- Conformance: `runtime/code_rules.json` (static rules and per-platform
  defaults) and `wire/delivery_metadata.json` (`applyAt` metadata and
  per-platform defaults on the wire); the fixture and manifest schemas take
  the new members.

### Changed

- **Potentially breaking. Hash version 1: a percentage or variant weights,
  not both.** Version 1
  reads one bucket for both decisions, so a variant pick inside a
  percentage only sees buckets below it and leans towards the first
  variant. `Ramp` on a version 1 rule with weights, `SetVariants` on one
  with a percentage, and any operation that would leave a running version 1
  rule with both now fail with `:invalid`. A stored version 1 rule with both
  fails its flag with `PARSE_ERROR`. Version 2 rules are unaffected. Clearing
  weights (`SetVariants` with `{}`) is still allowed.

  A version 1 rule needs the flag to declare `bucketing: { version: 1 }`.
  Before upgrading, check for stored rules in this state: `flags:stale`
  now lists them ("hash version 1 with a percentage and variant weights").
  To repair one, keeping whichever decision you want: `Pause`, then
  `SetVariants` with `{}`, then `Ramp` with `bps:` and `value:` (what the
  percentage serves), then `Start`. A running rule can't be edited in
  place, because each step must leave it servable; a paused one can.
- `Runtime::ActiveRecordStore` and `Runtime::Models` are declared with
  `autoload` instead of required on first use, so tapioca's gem RBIs include
  them. ActiveRecord still loads only when the store is used.

### Fixed

- **`Bucket.sql_v2` treated tab-, newline-, vertical-tab-, form-feed- and
  carriage-return-only keys as real keys**, giving them a bucket where
  `Bucket.v2` returns nil. Postgres `btrim` removes only spaces by default;
  both twins now trim the same characters as `String#strip`. Keys with any
  other character are unaffected.

### Compatibility

- The manifest schema gains two optional flag members. The gem's reader
  ignores unknown members, but a client check that validates against the
  0.4.0 schema (which allows no unlisted members on a flag) refuses a
  manifest that declares `platform_default` or `apply_at`; update its schema
  copy before adopting either.
- **For client-library maintainers:** `wire/delivery_metadata.json` is a
  wire-scope fixture (an optional `metadata` member on OFREP success
  entries), `runtime/code_rules.json` adds `registry.static_rules` and
  `platform_default` to fixture declarations, and `manifest.schema.json`
  gains `platform_default` and `apply_at` on flags. Update fixture runners
  and schema copies before consuming a 0.5.0 manifest or fixture set.

## [0.4.0] - 2026-11-25

### Added

- **Client registry.** `client :name, platform:, min_version:, since:,
  recommended:, available:, store_url:, store_lookup:, grace:, group:` in
  config/flags.rb (`StandardFlags::ClientApp`). `since:` is required with
  `min_version:` (a Time or DateTime counts as its UTC date); a raised
  minimum is enforced from `since + grace` (whole days, default 7, UTC
  dates), so raising `min_version:` means moving `since:`. Clients are
  unique per platform within a `group:`. Validated at boot, including flag
  pins that would collide with a client's pins. `Registry#clients` and
  `Registry#client_for(platform, group:)`.
- ENV break-glass pins `STANDARD_FLAGS_CLIENT_<NAME>_MIN_VERSION`, `_SINCE`,
  `_RECOMMENDED` and `_AVAILABLE` beat the code and any store lookup. A
  raised `_MIN_VERSION` without `_SINCE` is ignored, so a break-glass raise
  gets its own grace window; a lowered one needs no `_SINCE`. A pin lowers
  the minimum only when every version meeting the code's minimum also meets
  it, so a prerelease of the code's minimum is a raise. Pins in force
  are listed in `Diagnostics.report[:clients]` (never health warnings);
  ignored pins are health warnings, by name only. Client pins are no longer
  listed as unknown `STANDARD_FLAGS_*` variables.
- **Store ceiling.** The enforced minimum, and the recommended version, are
  never above the newest version known to be in the store: a pinned
  `_AVAILABLE`, else the client's `store_lookup:` answer, else `available:`.
  A lookup belongs to one client and only caps that client; it answers its
  last known version at once and never waits on the network.
  `StandardFlags::Stores::AppStore.new(bundle_id:, country:)` asks Apple's
  public iTunes lookup API in the background (a thread; one refresh at a
  time per process, a forked child starts its own): at most hourly, backing
  off from 5 minutes up to an hour after failures (a runner that can't
  start counts as one), with one overall 5-second deadline per fetch,
  shorter phase timeouts, the connection closed on every path, and a 256 KiB
  body cap; `refresh!` fetches synchronously. Failures emit
  `store_lookup_failed.standard_flags` (`store`, `client`, `reason`) after
  the fetch has ended. Google Play has no public API, so Android
  uses `available:` alone.
- **`StandardFlags::ClientStatus.for(client, group:)`** and the
  `StandardFlags::ClientStatus::Controller` mixin
  (`standard_flags_client_status group:, max_age:`; action `client_status`),
  for `GET /client/status`, routed before sign-in. It answers `{status,
  platform, version, min_version, recommended, enforce_at, store_url}` with
  `status` one of `ok`, `upgrade_recommended`, `upgrade_required` or
  `unknown` (an unknown platform or version is never told to upgrade),
  `Cache-Control: max-age=60, private` and a Vary on the client headers.
  A prerelease of exactly the minimum or recommended version meets it.
  Works on API and Base controllers.
- **426 guard.** `requires_client_version only:, except:, group:, with:, override:` on
  `StandardFlags::Controller` answers 426 `client_upgrade_required` through
  `with:`, `config.controller_responder` or a JSON:API body with `meta:
  {min_version, store_url}` (always JSON, whatever the Accept header),
  handing responders a `StandardFlags::Controller::UpgradeDenial`.
  One guard per controller hierarchy: a second declaration (in the class or
  under an inherited one) raises `ConfigurationError` unless it passes
  `override: true`; `skip_client_version_check only:, except:` narrows an
  inherited guard. Builds in their grace window pass; unknown versions pass
  unless `config.require_client_version = true`. The guard, the status
  endpoint and the flag guards read the same client
  (`standard_flags_upgrade_client`): the client the request context names,
  whole, else the X-Client-* headers' client, whole. `StandardFlags::ClientUpgradeRequired` can be raised by app code
  and is answered the same way, even past an app's later `rescue_from
  StandardError`.
- **Compatibility windows.** `compat :k, until_clients: { platform =>
  "version" }`. With `config.track_compat = true` (off by default; needs
  runtime rules), each evaluation counts a hit per platform, and the oldest
  client version for allowlisted platforms (a hint from untrusted headers;
  it starts over after 14 idle days). Counts are written behind to the new
  `standard_flags_compat_stats` table: never during an evaluation, at most
  once per `evaluation_tracking_interval` per process, failed writes
  included (one `compat_tracking_failed` event per interval, reported once
  per process). Every successful write refreshes each window's tracking
  marker (first seen, last flushed), at least once per interval. Operator
  reads don't count; a forked child drops inherited counts. `flags:stale`
  says a window can be removed only after 14 days of tracking, a successful
  write within 2 days, 14 days without hits, and once it has passed on every
  listed platform; it says "not enough data" or "tracking unhealthy since"
  otherwise.
  `Diagnostics.report[:compat]` and the MCP `get_flag` tool (for compat flags
  with a window) show the counts, `tracking_since` and `last_flushed_at`. Stores gain
  `record_compat` and `compat_stats` (nil from stores that don't keep them).
- The migrations generator writes a second, additive migration,
  `create_standard_flags_compat_stats`. Rerunning it adds only what is
  missing: a migration is skipped when its file exists or its table already
  exists in the database (`--no-check-tables` skips that check). The runtime
  store's readiness doesn't depend on the new table.
- `conformance/wire/client_status.json` (scope `wire`, suite
  `client_status`): recognised platforms, registry, header values and today
  in, the status payload out, for client libraries' upgrade-state parsing.
  `conformance/upgrade/client_status_server.json` (scope `server`) adds ENV
  pins and store lookups.
- **Manifest version 2.** `standard_flags:manifest` writes `"version": 2`:
  a top-level `audiences` map (`{ name => { "public" => bool } }`), each
  flag's `audiences` as `{ audience => [every wire name] }`, `min_client`
  (always present), `permanent` (kinds `flag` and `mode`), and `remove_by`
  and `final` when declared. Tombstones with deprecated wires carry `serve`,
  `until` and `until_clients`. A top-level `clients` object holds the client
  registry as declared in code (platform, group, min_version, since, grace in
  days, recommended, available, store_url, and whether a `store_lookup` is
  configured); ENV pins and lookup answers never appear. `owner:` and `description:` are deliberately
  left out. The schema ships as `conformance/schema/manifest.schema.json`.
  `StandardFlags::Tooling::Manifest.read` reads version 1 and 2 files. It
  refuses what the schema rejects, plus a non-integer version, non-calendar
  dates (a flag's `remove_by` included) and a wire listed twice for one
  audience. A version 2 tombstone's `serve` needs `until_clients` as well as
  `until`. `#digest` is the SHA-256
  of the canonical render. The JSON layout is pinned by explicit generator
  options.
- **`standard_flags:manifest:check BASE= [BASE_OPTIONAL=1]`** for server
  CI (`StandardFlags::Tooling::ManifestCheck`).
  - Exit 1 when the committed manifest is stale or missing (CRLF line
    endings and trailing newlines are tolerated), with the changes listed
    per flag and tombstone.
  - Exit 2 when the contract breaks: a wire the baseline told an audience is
    gone and no tombstone still serves it (`until:` today or later, UTC); a
    wire changed type; or a public audience serving wires became private.
  - Exit 2 too when `BASE` is missing or unreadable (a stale committed file
    is still reported), or when a manifest can't be read. `BASE_OPTIONAL=1`
    forgives only a `BASE` file that doesn't exist.
  - Without `BASE` the committed file is the baseline, with a warning.
  - A deprecated wire past its `until:` may be dropped. An earlier `until:`
    is a warning, and so is a new wire whose Kotlin name is an existing
    wire's.
  - The README has a CI snippet that fetches the base ref explicitly.
- **`standard_flags:kotlin`** (`config.kotlin_path`, default
  `config/StandardFlags.kt`; `config.kotlin_package`, default none) writes
  plain Kotlin with no dependencies:
  - `StandardFlagsManifest` (`VERSION` and `SHA256` of the manifest);
  - `FeatureType`;
  - per audience, `enum class <Audience>Feature(val wire: String, val type:
    FeatureType)` in wire-name order with `fromWire`, with deprecated static
    wires marked `@Deprecated`;
  - per mode or experiment exposed to any audience, `enum class
    <Key>Value(val value: String)` with `fromValue`.

  The generated source is ASCII.

  Names are stable across regenerations: the task keeps every entry name the
  existing file has (`Kotlin.new(previous:)`) and names only new wires and
  values. A new name never fails on a clash:
  - when wires of one audience map to the same name, the spelling that
    already is the name (snake_case, else SCREAMING_SNAKE_CASE) keeps it,
    unless an existing wire holds it, and other spellings get a suffix from
    the SHA-256 of their exact spelling;
  - when values of one flag do, later ones get the first free `_2`, `_3`, …

  `Tooling::Kotlin::NameClash` is left for clashing type names and
  non-identifiers. An invalid package name raises `ConfigurationError`.
- **TypeScript:** `standard_flags:typescript` adds a `<Audience>Wire` union
  per audience (deprecated static wires included), `WiresByAudience`, and
  the OFREP types: `OfrepEvaluationRequest` (`appVersion` or `app_version`), `OfrepEvaluationSuccess`,
  `OfrepEvaluationFailure`, `OfrepEvaluation`, `OfrepBulkResponse`,
  `OfrepFlagNotFound`, `OfrepInvalidContext`, `OfrepReason`,
  `OfrepErrorCode` and `OfrepBulkResponseByAudience`. The existing
  interfaces and types are unchanged.
- **Conformance:**
  - `conformance/wire/manifest_check.json` (suite `manifest_check`, scope
    `wire`, 30 cases). Each case takes a committed and a current manifest
    plus today's date. It expects `invalid` (naming the manifest to refuse),
    or ok/stale/breaking with removed wires, type changes and audiences made
    private. A client's contract check shares these semantics.
  - `conformance/wire/client_state.json` gains strict-JSON cases: unquoted
    literals, single quotes, unquoted keys, malformed numbers, trailing
    commas, raw control characters, invalid escapes, and nesting beyond the
    new `limits.max_nesting` (100), and lone or reversed surrogate escapes. It
    also gains a version rule: a `metadata.version` is kept only when it is
    1 to 256 characters of printable ASCII without a space or `"`, so an
    oversized version can't wedge If-None-Match requests.

### Changed

- The committed manifest's format is version 2. Regenerate it after
  upgrading (`bin/rails standard_flags:manifest`). A tool that read version
  1's `audiences` (`{ audience => first wire }`) or `wires` now reads
  `audiences` (`{ audience => [wires] }`). `standard_flags:manifest:check`
  reads a version 1 file, reports it stale, and still checks its wires.

### Removed

- **Breaking: `legacy_parser:` and `legacy_true:`.** The exact legacy
  reader (`legacy_parser: :exact`, which read a legacy `env:` name the way
  `ENV["X"] == "on"` did) is gone. Declaring either option now raises
  `ArgumentError` naming the replacement: set the canonical
  `STANDARD_FLAGS_<KEY>` variable, which the strict parser reads. Legacy
  `env:` names and `inverted:` are still supported, and are always read
  strictly, so `true`/`ON` now turn such a flag on and a set-but-blank value
  is unset instead of off. The `legacy_exact.json` conformance fixture and
  the schema's `legacy_parser`/`legacy_true` properties are removed.

## [0.3.0] - 2026-11-25

### Added

- **Client context.** `StandardFlags::Client` (platform, version, build), a
  frozen Hash subclass, so `context.client` keeps 0.2.2's Hash reads, with
  typed readers. `Client.from_headers(headers)` reads `X-Client-Platform`,
  `X-Client-Version` and `X-Client-Build` (`config.client_headers`); the
  platform is downcased and must be in `config.client_platforms` (default
  android, ios, web, desktop), the version must parse and the build must be
  1 to 18 digits. A bad version or build is dropped; a bad platform becomes
  `"unknown"`, which fails every platform-scoped rule condition. Each emits
  `client_invalid.standard_flags`; nothing raises (invalid UTF-8 included)
  or reports. No headers gives an empty client, which rules read as 0.2.2
  read an empty client.
- `StandardFlags::Controller` reads the headers once per request
  (`standard_flags_client`; empty when there is no request) and evaluates
  guards and payloads for `standard_flags_context` plus that client, unless
  the context already names one. `standard_flags_request_context` and
  `standard_flags_reader` give actions the same context.
  `config.read_client_headers = false` opts out.
- `Context.wrap(value, client:)` and `Context#with_client`, so `for:` can
  carry a client. Jobs' `requires_flag` takes `client:` (a value or a lambda
  run in the job), and the MCP tools take `client:`
  (`StandardFlags::MCP.tools(client:)`).
- **Versions and portable ranges.** `StandardFlags::Version` (SemVer 2.0 with
  `MAJOR.MINOR` and `MAJOR` shorthands, SemVer precedence, build metadata
  ignored) and `StandardFlags::VersionRange`: space-separated comparators
  (`>=`, `>`, `<=`, `<`, `=`), all of which must hold, with `||`
  alternatives, e.g. `>=1.4.0 <2.0.0 || =0.9.5-beta.1`. Kotlin and
  TypeScript clients can implement the same syntax.
- **Build conditions.** Runtime rules take `conditions.builds`
  (`{ platform => range }` over integers, e.g. `>=120 <200`, as
  `StandardFlags::BuildRange`), checked with version ranges; both must hold.
  `SetConditions` and `Testing.rule` take `builds:`.
- **`StandardFlags::FeatureDisabled`**, a raisable `feature_disabled` with
  the flag's `key`, wire name (`feature`) and `status` (403), and
  `StandardFlags.require!(key, for:)`, which raises it.
  `StandardFlags::Controller` renders it exactly like a `requires_flag`
  denial, through `config.controller_responder` when set, even when the app
  declares `rescue_from StandardError` after the include; a 404 one answers
  like `error: :not_found`.
- **Gated MCP tools.** `StandardFlags::MCP::Gated` gives an app's own tools
  `requires_flag :key` (with optional `for:` and `client:`), in every
  subclass. A call while a flag is off returns
  `{"error":{"code":"feature_disabled",...}}` without running the tool.
  `StandardFlags::MCP.visible(tools, actor:, context:, client:)` leaves such
  tools out of `tools/list`, and `StandardFlags::MCP.call(tool, arguments,
  actor:, context:, client:)` calls with the same evaluation. The gate is
  evaluated once per call, however deep the subclasses. A `FeatureDisabled`
  raised inside any tool becomes that error. The gem's own tools are not
  gated.
- Conformance: `runtime/client.json` (neutral ranges, prerelease ordering,
  shorthand versions, build ranges, no-platform and unknown-platform
  clients; RubyGems cases marked `"scope": "server"`),
  `versions/version_ranges.json` (versions and builds, for non-Ruby
  clients; also run through the server's read path, with the five cases
  where the server's RubyGems fallback differs marked `server_matched`) and
  the server-only `versions/legacy_ranges.json`. Every existing
  runtime case with a version range also runs with the range in canonical
  neutral form.
- **Client delivery.** `StandardFlags::Delivery.build(audience, context)`
  returns OFREP evaluation entries (`key` = wire name, `value`, `variant`,
  `reason`; OFREP's `errorCode`/`errorDetails` for a flag whose evaluation
  failed) for every wire the audience is told about, plus tombstones'
  static wires, and an ETag: the SHA-256 of the audience and the canonical
  JSON of the entries, never the config revision. No flag keys, rule IDs,
  env var names, unit keys or unexposed flags.
- **OFREP endpoint mixin.** `StandardFlags::OFREP::Controller`
  (`ActionController::API`, or `::Base` with an explicit
  `csrf: :skip | :protect`; leaving it out raises
  `StandardFlags::ConfigurationError`) with `standard_flags_ofrep audience:`
  serves `ofrep_evaluate_flags` (bulk, with ETag, 304 on If-None-Match,
  `Cache-Control: no-cache, private` and a Vary on Authorization and the
  client headers) and `ofrep_evaluate_flag` (one wire, with a strong ETag;
  404 FLAG_NOT_FOUND for anything the audience isn't told). The app draws
  the routes and authenticates. Units come from `standard_flags_context`,
  never the body's `targetingKey`; the body only adds client attributes,
  headers win, and with `read_client_headers` off neither counts. Before
  Rails parses anything, the mixin answers a non-JSON Content-Type 415 and
  an oversized (64 KiB, bounded read), non-UTF-8 or malformed body 400
  INVALID_CONTEXT, outside the rescue chain. Validated against the OFREP
  OpenAPI document 0.4.0.
- **Embeds.** `StandardFlags.payload(audience, for:, client:, format: :ofrep)`
  and `standard_flags_payload(audience, format: :ofrep)` return the bulk
  body (`{ "flags", "metadata" => { "version" => etag } }`) for bootstrap
  responses, device check-ins and MCP whoami. The flat format stays the
  default.
- **`expose:` aliases.** An audience may list several wire names for one
  flag (`expose: { mobile: %i[chat_enabled insights_enabled] }`), each
  serving the same evaluation. `Definition#wire_names`, `Registry#wires`.
  The manifest keeps `audiences` (first wire, as in version 1) and adds
  `wires` for flags with aliases; the TypeScript interfaces list every alias.
- **`min_client:`** (`{ platform => "version" }`) leaves a flag out of
  OFREP payloads for clients on a listed platform below the minimum, of
  unknown version, or with no (or an unrecognised) platform. Refused on a
  kill switch, which must reach every client.
- **Deprecated wires.** `tombstone ..., serve: { audience => { wire =>
  value } }, until: "YYYY-MM-DD", until_clients: { platform => "version" }`
  keeps a removed flag's client wires answering a static value (reason
  STATIC) through `until:` (required; a UTC date), and only for clients
  below `until_clients:`. `flags:stale` lists a `serve:` block past
  `until:` as removable. The manifest doesn't list tombstones' static wires
  or `min_client:` yet: the version 2 manifest (next release) adds both.
- **`config.audiences`**: the audiences an app serves (an Array, or a Hash
  with `public:` and `unit:`). When set, undeclared `expose:`/`serve:`
  audiences fail boot. A `public: true` audience is the only kind an
  `anonymous: true` OFREP controller serves, evaluated with no actors
  (`StandardFlags::AnonymousContext`; runtime rules skip segments for it),
  the audience's `unit:` keyed by the body's `targetingKey` (use random,
  unguessable install IDs: pre-auth answers are public). A public flag whose
  rule has members or cohorts logs `public_targeting.standard_flags` when
  rules load and shows in the diagnostics.
- `Client.from_context(fields)` checks OpenFeature context fields like
  headers; the OpenFeature provider and the OFREP body share
  `Client::CONTEXT_FIELDS`.

### Changed

- **The conformance suite moved to a top-level `conformance/` folder and
  ships in the gem**, with a JSON Schema (`conformance/schema/fixture.schema.json`)
  every fixture validates against and a README. Each file is tagged `suite`
  and `scope` (`server` or `wire`). New wire suites: `wire/delivery.json`
  (context in, OFREP entries and ETag out) and `wire/client_state.json`
  (payloads in, client reads out), which Kotlin and TypeScript clients can
  run without Ruby.

- Client conditions in runtime rules compare with `StandardFlags::Version`
  and `VersionRange`. Ranges stored by 0.2.x that only RubyGems can read
  evaluate exactly as `Gem::Requirement` did: translated where the neutral
  syntax can hold them (`~> 1.4` reads as `>=1.4.0 <2.0.0-0`, so
  `2.0.0-beta.1` still misses it), and evaluated by RubyGems otherwise
  (`>= 1.4.0.1`, and any prerelease operand such as `= 1.4.0.beta`, which
  RubyGems orders differently). A string valid in both syntaxes
  (`>= 1.4.0`, `>= 1.0.0-alpha`) is read as neutral, so SemVer client
  versions compare by SemVer. A client version outside SemVer (`1.4.0.1`,
  `1.4.0.beta`, a `Gem::Version`, a Float) is still read by RubyGems against
  any range RubyGems can read. Ranges only the neutral syntax can read
  compare SemVer only.
- Deliberate: build metadata in a client version passed in a context's
  client Hash is ignored, as SemVer says, so `version: "1.4.0+381"` now
  meets `~> 1.4` and `>= 1.4`; 0.2.2 refused it. The header path accepts it
  too.
- `SetConditions` stores version ranges in the neutral syntax where it can:
  a neutral range as given, a RubyGems one translated (`">= 1.4, < 2"` is
  stored as `">=1.4.0 <2.0.0"`), and one the neutral syntax can't hold as
  given.
- `Context.wrap(value, client: {})` leaves the context's client as it is,
  as `client: nil` does.
- `requires_flag` denials' `feature` is always a String.
- README: the header, results, roadmap and health-check notes describe
  0.2.2 rather than 0.1.0.

### Removed

- `StandardFlags::Operations::SCOPES`, an unused constant. The scopes are
  the strings `config.authorize` receives.

## [0.2.2] - 2026-11-23

### Changed

- **`SetValue` on a draft rule starts it.** A draft serves the code default,
  so setting a value on a flag nobody had touched (through `SetValue`,
  `flags:set` or the MCP `set_flag_value` tool) used to succeed and change
  nothing until someone also ran `Start`; "set the kill switch off" did
  nothing. Now `SetValue` with a value on a draft rule, including the one it
  creates on first use, moves it to running in the same write: one
  transaction, one revision, one `standard_flags.flag.value_set` event and
  audit row whose before and after show both the status and the value. The
  running rule is checked as `Start` checks it; a failure fails the whole
  operation with `:invalid` and changes nothing. The Result's value, the
  event and the audit row carry `started: true`; no separate `started` event
  is published. Clearing the value (`nil`) never starts a rule.
- **`SetValue` on a paused rule warns.** The rule stays paused and the value
  is stored; `StandardFlags::Result#warnings` (new, empty by default) carries
  `rule is paused; the value is stored but not served until Start`. A stopped
  rule keeps its existing behaviour.
- `flags:set` prints `started` or the paused warning, `set_flag_value`
  returns `started` and any `warnings`, and the admin generator's flash
  shows them. Ramp, SetVariants, SetConditions, member and cohort changes on
  a draft still leave it a draft, and Restore still puts back exact statuses.

## [0.2.1] - 2026-11-23

### Fixed

- **Booting with standard_health 0.9 loaded first.** The standard_health load
  hook was registered before `StandardFlags.registry` was defined; standard_health
  0.9 runs its hooks at require time, so the hook fired mid-require and the app
  failed to boot with `undefined method 'registry'`. The hook is now registered
  at the end of `standard_flags.rb`.

## [0.2.0] - 2026-11-23

### Added

- **Runtime rules (read path), opt-in.** `config.runtime_rules` (default
  false) and `config.refresh_interval` (default 5 seconds). With runtime rules
  off, behaviour is unchanged and the gem never loads ActiveRecord.
- **Migrations generator.** `bin/rails g standard_flags:migrations`, and
  `standard_flags:install --runtime`, write one migration creating
  `standard_flags_rules`, `standard_flags_cohorts`,
  `standard_flags_memberships` and the single-row `standard_flags_state`, with
  UUID keys when the app generates them. It passes StrongMigrations.
- **Runtime resolver** between the ENV pin and the code default. Draft and
  paused rules serve the code default, stopped rules their stop value, and
  running rules walk deny, allow, cohorts, segments, client conditions,
  percentage and variants, then the fallthrough. `Evaluation#rule_id` names
  the step that decided. A missing unit key returns `TARGETING_KEY_MISSING`;
  an unservable stored value fails only its flag with `PARSE_ERROR`.
- **Process cache** of the rules table: an immutable snapshot refreshed
  lazily on evaluation when the revision moves, no background thread, last
  good snapshot (marked stale) on database errors, code defaults before the
  first load.
- **Memberships** read in one query per unit key per unit of work, skipped
  when no rule could match; `StandardFlags.preload(unit, records_or_keys)`
  reads many in one query and never raises. A failed lookup is remembered
  for the unit of work; its flags skip members and cohorts and carry on with
  reason `ERROR` / `GENERAL`.
- **One rules snapshot per unit of work**, pinned by the first evaluation,
  so a request or job never mixes revisions.
- **Stores.** `StandardFlags::Runtime::ActiveRecordStore` (the default) and
  `MemoryStore` (specs, apps without a database), via `config.runtime_store`.
- **Registry.** `unit ..., key: ->(actor) { ... }` normalises unit keys
  (default `record.id.to_s`, else the value; blank is missing).
  `bucketing: { version: 1 | 2, salt: }` on flags, modes and experiments.
- **`config.segment_resolver`** answers segment conditions.
- **Test helpers** `with_rule`, `with_members` and `with_cohort` (and
  `StandardFlags::Testing.rule/members/cohort`), backed by `MemoryStore` and
  reset after each example.
- **Health and diagnostics.** The health check fails when runtime rules are
  on and their tables are missing. It warns when the store can't be reached,
  on a stale snapshot, when prepared statements are off (unit keys would be
  inlined into SQL text), and on rules for undeclared or tombstoned keys.
  Diagnostics and `flags:list` show each rule's status and the snapshot's
  revision and age.
- **Privacy.** With runtime rules on, `unit_key` is added to
  `ActiveRecord::Base.filter_attributes` so SQL logs filter it; `Membership`
  hides it from `inspect` and `pp`; read errors are reported by class only.
- **standard_health contributions.** On standard_health 0.9+, the gem
  contributes its check (`:standard_flags`, non-critical) to
  `register_default_checks` and declares the pins of `forbidden_in:` flags in
  the env audit. Registering `StandardFlags::HealthCheck` by hand still works.
- **`config.error_reporter`** = `->(error, context) { ... }` replaces
  `Rails.error` for every report the gem makes, falling back to `Rails.error`
  if it raises.
- **Notifications** `runtime_refresh`, `runtime_stale`, `rule_invalid` and
  `targeting_key_missing` (`.standard_flags`), with Logger lines.
- **OpenFeature provider (optional).** `require "standard_flags/open_feature"`
  defines `StandardFlags::OpenFeature::Provider` for the `openfeature-sdk`
  gem, which the app brings (it is not a dependency; requiring the file
  without it raises a `LoadError` that says so). Booleans answer
  `fetch_boolean_value`; modes and experiments answer `fetch_string_value`.
  Other pairings return the caller's default with `TYPE_MISMATCH`, and
  unknown keys return it with `FLAG_NOT_FOUND`, even when strict. Reasons and
  error codes map one to one, `ENV_PIN` and `KILL_SWITCH` pass through, and
  `kind`, `rule_id` and `source_env_var` go in `flag_metadata`. The
  evaluation context maps to a `StandardFlags::Context`: `targeting_key` and
  unit-named fields are unit keys, used as given (no `from:` or `key:`);
  `platform`, `appVersion`/`app_version` and `build` become the client. Only
  the flag's own unit key (or `targeting_key`) must be a scalar; other units'
  non-scalar fields are dropped. `env` is ignored unless the provider is built
  with `allow_env_override: true`. The segment resolver receives keys, not
  records, under OpenFeature.
- **Bounded report registry.** The once-per-process report memory holds at
  most 1,000 tokens. Past that it stops recording (and reporting) new ones
  and emits one `report_registry_full.standard_flags` notification, so
  distinct unknown keys can't grow memory without limit.
- **Conformance** fixtures for runtime rules
  (`spec/fixtures/conformance/runtime/`), and a Postgres CI job that runs the
  database specs, including `Bucket.v2` against `Bucket.sql_v2`.
- **Write path.** `StandardFlags::Operations`: `Start`, `Pause`, `Stop`,
  `Ramp`, `SetVariants`, `SetValue`, `SetConditions`, `AddMembers`,
  `RemoveMembers`, `CreateCohort`, `ArchiveCohort`, `AttachCohort` and
  `DetachCohort`, each called as
  `.call(key_or_cohort, actor:, reason:, expected_revision: nil, **args)` and
  returning a `StandardFlags::Result` (`success?`, `value`, `errors`, `code`).
  Each authorises through `config.authorize` (scopes `flags:read`,
  `flags:write`, `flags:ramp`; the default allows only
  `StandardFlags::Actor.system` actors), refuses unknown, tombstoned and
  ENV-pinned flags (`:pinned_by_env`, naming the variable), and writes in one
  transaction: the rule is created on first use (salt and hash version from
  `bucketing:`, else random and v2) and locked, `expected_revision` is
  checked against its `lock_version`, the change is validated (a rule left
  running is checked whole, as `Start` checks it), and the state revision
  moves on. Results carry `revision` (what `expected_revision` is checked
  against: a rule's `lock_version`, the store's revision for cohorts) and
  `store_revision`. A success means the write committed: a transaction that
  a swallowed error aborted fails with `:store_error`. Locks are taken in one
  order (owner, cohorts by id, memberships, state row). `CreateCohort` on a
  taken key, even a concurrent one, fails with `:already_exists`.
  `AttachCohort` and `DetachCohort` authorise the cohort as well as the flag.
  `config.actor_resolver` defaults to `Current.user`.
- **Validation on write**, with configurable limits: `max_members` (10,000
  live members per rule or cohort), `max_keys_per_operation` (1,000),
  `max_cohorts_per_rule` (20) and `max_conditions_bytes` (64 KB).
- **Audit.** Every operation records the actor, the reason and the full rule
  or cohort state before and after, and publishes
  `standard_flags.flag.*` / `standard_flags.cohort.*`
  (`StandardFlags::Events.auditable`) plus `change.standard_flags`. With
  standard_audit loaded, one audit row per change, in a savepoint inside the
  write, through its subscriber when the app subscribes to the events, else
  through `StandardAudit::Operation#audit!`; `raise_on_audit_write_error`
  fails the operation on either path. Everything else (the events when
  standard_audit doesn't need them in the transaction,
  `change.standard_flags`, notifiers, cache expiry) runs after the commit.
  Membership changes record the unit, the value and counts, never a unit
  key, and memberships are inserted with bound values, never inlined SQL.
- **Soft-deleted memberships and purge.** `RemoveMembers` sets `removed_at`;
  `flags:purge` and `StandardFlags::PurgeJob` delete removed and expired
  memberships older than `config.membership_retention` (90 days), locking
  the rules and cohorts it recounts first.
- **Rake tasks** `flags:show`, `flags:set`, `flags:ramp`, `flags:start`,
  `flags:pause`, `flags:stop`, `flags:members:add`, `flags:members:remove`
  and `flags:purge`, each with a required `REASON=`, run as the system actor.
- **`last_evaluated_at` write-behind.** Each process records the flags it
  evaluates and writes them when a unit of work ends (the executor's
  `complete` hook), at most once per `config.evaluation_tracking_interval`
  (an hour) per process, in one `UPDATE` that skips locked rows and leaves
  `lock_version` and `updated_at` alone. Never during an evaluation or
  inside an open transaction; `config.track_evaluations = false` turns it
  off.
- **`flags:stale`** also lists rules at 100% or stopped for 30 days, rules
  not evaluated in 14 days, rules for undeclared or tombstoned keys, and
  memberships due for purge.
- **Revisions never repeat.** `standard_flags_state.revision` is a
  `bigserial`, and every write sets it to the sequence's next value
  (`StandardFlags::Runtime.bump_revision!`), so a revision taken by a write
  that rolled back is never committed again for different rules; a process
  that loaded the rolled-back rules reloads at its next check. A missing
  state row (a database built from `schema.rb`) is created by the next
  write; until then the revision reads as none, every check reloads, and the
  health check warns.
- **Conformance** fixtures for the write path
  (`spec/fixtures/conformance/operations/`).
- **Operator tools (`StandardFlags::MCP`).** `list_flags`, `get_flag`,
  `start_flag`, `pause_flag`, `stop_flag`, `ramp_flag`, `set_flag_value`,
  `list_members`, `add_members`, `remove_members`, `list_cohorts` and
  `get_cohort`: plain objects with `name`, `description`, `input_schema` and
  `call(arguments, actor:)`, returning JSON-safe Hashes or
  `{ "error" => { "code", "message" } }`, with no MCP framework dependency.
  Reads need `flags:read`, filter cross-references (a cohort's attached
  flags, a flag's cohorts) the same way, and never mark a rule as evaluated;
  writes go through the operations and need a reason. `get_flag` names an
  ENV pin's variable, never its value. Unit keys are masked (`•••4567`)
  unless `list_members` is called with `reveal: true`, a reason and
  `flags:write`; a reveal publishes and audits
  `standard_flags.members.revealed` with counts only. `get_flag` with a
  `unit_key` is a reveal too (`flags:write`, a reason,
  `standard_flags.flag.probed`). Both fail closed under standard_audit's
  `raise_on_audit_write_error`, including when its subscriber would swallow
  the failure. One tool instance can serve concurrent calls from different
  actors.
- **Admin page generator.** `bin/rails g standard_flags:admin` writes a
  controller (index, show, one action per operation; configurable base class,
  path and signed-in-user method, answering 401 when nobody is signed in),
  routes, and two Inertia pages in plain markup typed from the generated
  TypeScript. Unit keys are posted as `unit_keys`, which Rails' default
  parameter filter keeps out of logs. Pinned flags are read-only, labelled
  "Pinned by environment (VAR)".
- **TypeScript** output adds `FlagKey`, `FlagValues` and the shapes of the
  MCP tools' results (`FlagList`, `FlagDetail`, `FlagMemberPage`,
  `FlagAuditEntry`, ...).
- **Restore.** `StandardFlags::Operations::Restore` and `flags:restore AT=
  [KEYS=] [APPLY=1] REASON=` put rules (from standard_audit's audit log) and
  memberships (from the memberships table) back as they were at a past time:
  a dry run by default; applied as the system actor, each flag (settings,
  cohorts, members) and each cohort's members in one write with one
  revision bump and one `standard_flags.flag.restored` /
  `standard_flags.cohort.restored` row, cohorts first, removals before
  additions, expecting each rule's planned revision, with partial failure
  reported per target. Skips flags with no audit history at T, pinned flags
  and times older than `config.membership_retention`; `AT=` must name its
  zone.
- **Operator store reads.** `Store#members` (a page of an owner's
  memberships) and `Store#members_at` (as of a time), on both stores;
  `StandardFlags::AuditTrail` reads rule history and recent entries from
  standard_audit's `audit_logs`; `Registry#with_unit_key`.
- **`legacy_parser: :exact`** (with `legacy_true:`, default `%w[on]`) reads
  legacy `env:` names the way an exact `ENV["X"] == "on"` reader did: on/off
  kinds are on only for a `legacy_true:` value and pinned off by any other
  value, including a set-but-blank one (an unset variable still falls
  through; inverted names keep blank as unset); modes and experiments match
  a value exactly and treat blank as unset. The
  canonical `STANDARD_FLAGS_<KEY>` pin stays strict. Conformance fixtures in
  `legacy_exact.json`.
- **Mode lifecycle.** `mode` accepts `remove_by:` with `final:` (one of its
  values), or `permanent: true`, with the same rules as `flag`. Stale modes
  appear in `flags:stale`, Diagnostics and the health check's warnings.
- **`StandardFlags.sensor(..., report: false)`** swallows an observe error in
  sensor mode without reporting it; the notification still carries the error
  class. The default still reports.

### Changed

- **A changed membership is versioned.** `AddMembers` on a live member with
  a different value or expiry marks the old row removed and inserts a new
  one (re-adding it unchanged writes nothing), so Restore can read the value
  a member had at a past time. Purge deletes the old rows after the
  retention as usual.
- The manifest's `permanent` key is now on entries of kind `mode` as well as
  `flag`. Regenerate a committed manifest after upgrading.

### Fixed

- **Overrides set in an `around` hook were discarded.** `standard_flags/rspec`
  reset overrides in `config.before`, which runs inside `example.run`, so
  `around { |ex| with_flag(:x, true) { ex.run } }` read the code default. The
  reset now runs in a config-level `around` hook, outside every group-level
  one, and overrides set before an example starts fail it with a clear error
  instead of being dropped. `flags:` metadata and `before` hooks work as
  before. `StandardFlags::RSpecSupport.install(config)` wires the helpers into
  a custom configuration.

### Changed

- **`forbidden_in:` guards can't be relaxed by a context environment.** A
  flag is forced off when either the context's `env` or the process's own
  environment (`registry.current_env`) is forbidden. Before, a
  `Context.new(env:)` naming an allowed environment skipped the guard.

## [0.1.0] - 2026-11-22

### Added

First release (0.1.0, Phase 1: registry, ENV layer and evaluation API; no
database tables).

- **Registry.** `StandardFlags.define` in `config/flags.rb`, loaded on boot
  and on every code reload. Kinds: `flag`, `kill_switch`, `mode` (presets
  `:sensor`, `:cutover`, `:shadow`, or `values:`), `experiment`, `compat`,
  and `tombstone`. Attributes: `owner:`, `description:`, `default:` (scalar
  or per environment), `env:`, `inverted:`, `forbidden_in:`, `fail:`,
  `expose:`, `unit:`, and `remove_by:` / `final:` (required on `flag`).
  `env_resolver` and `unit` declarations. Define-time validation raises
  `StandardFlags::DefinitionError`, including for a reused tombstoned key.
- **Resolution** in a fixed order: test override, `forbidden_in` guard, ENV
  pin (`STANDARD_FLAGS_<KEY>`, then legacy `env:` names), code default. One
  strict parser for every ENV value; rejected pins are ignored and reported
  once per process. Per-flag error isolation returns the `fail:` value with
  reason `ERROR`.
- **OpenFeature-shaped results.** `StandardFlags::Evaluation` with `value`,
  `variant`, `reason`, `error_code`, `rule_id` and `source_env_var`.
- **Read API.** `on?`, `off?`, `mode` (a `StandardFlags::Mode` with one
  predicate per value), `variant`, `evaluate`, `peek`, `snapshot`, and
  `StandardFlags::Context`. Memoised per unit of work through the Rails
  executor.
- **Sensor helper** `StandardFlags.sensor` for `preset: :sensor` modes.
- **Guards.** `StandardFlags::Controller` (`requires_flag`, JSON:API
  `feature_disabled` error, `standard_flags_payload`) and
  `StandardFlags::Job` (`requires_flag ..., retry:`, `StandardFlags::Disabled`).
- **Client payload.** `StandardFlags.payload(audience)` and `payload_digest`
  for exposed flags only, keyed by wire name.
- **Bucketing contract.** `StandardFlags::Bucket.v1`, `v2` and the Postgres
  twin `sql_v2`, with fixed test vectors. Not yet used by evaluation.
- **Conformance fixtures** in `spec/fixtures/conformance/` for evaluators in
  other languages.
- **Rake tasks.** `flags:list`, `flags:stale`, `flags:refs`,
  `standard_flags:manifest`, `standard_flags:typescript`.
- **Notifications** `evaluate`, `sensor`, `pin_rejected`, `forbidden` and
  `legacy_env` (`*.standard_flags`), with Logger, Metrics and opt-in Sentry
  subscribers.
- **Health and diagnostics.** Opt-in `StandardFlags::HealthCheck` for
  standard_health and `StandardFlags::Diagnostics.report`.
- **Install generator** `rails g standard_flags:install`.
- **RSpec helpers** (`require "standard_flags/rspec"`): `with_flag`,
  `with_mode`, `with_variant`, `flags:` metadata, automatic reset, strict
  unknown keys.
- **Permanent flags.** `flag ..., permanent: true` declares a standing
  switch (an environment permission, say) with no `remove_by:` or `final:`
  (both rejected when permanent). It may default off or on, is never stale,
  and shows as permanent in `flags:list`, `Diagnostics.report` and the
  manifest (`"permanent"` on entries of kind `flag`). Conformance fixture
  `permanent_flags.json`.
- **Per-guard controller responder.** `requires_flag :key, with:` takes a
  callable `(controller, denial)` or a Symbol naming a controller method
  `(denial)`, and overrides `config.controller_responder` for that guard
  only.
- **Job error class.** `StandardFlags::Job` `requires_flag :key, error:`
  raises an exception class, or what a proc returns, when the flag is off,
  so jobs that already `retry_on` their own error can adopt the guard.
  `error:` always raises: `retry: true` alongside it is redundant and
  `retry: false` is rejected.

### Fixed

- Rake tasks are defined once. The engine no longer loads
  `lib/tasks/standard_flags.rake` itself on top of Rails::Engine's own
  `lib/tasks` loading, which gave every task two actions (`flags:list`
  printed twice).

### Documentation

- README and the resolution-order docs state that test overrides (layer 1)
  beat `forbidden_in` guards (layer 2), so a spec proving a guard must use a
  real ENV pin rather than `with_flag`, with the pattern.
