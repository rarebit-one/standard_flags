# standard_flags conformance suite

These JSON files are the cross-language contract for standard_flags. The
Ruby gem runs every one of them. Client libraries (Kotlin, TypeScript) run
the `wire` ones. The suite ships inside the gem (`conformance/` in the
installed gem's directory). It is fixture format version 1.

Every file validates against [`schema/fixture.schema.json`](schema/fixture.schema.json)
(JSON Schema 2020-12). Each file has a `description`, a `suite`, which picks
the case shape, and a `scope`:

- `server`: ENV pins, legacy variables, runtime rules, the write path,
  bucketing and RubyGems-syntax ranges. Only server evaluators run these. Clients never evaluate rules.
- `wire`: what crosses the network and what a client does with it. Client
  libraries run these too.

A case may carry its own `scope`, which overrides its file's. In
`runtime/client.json`, cases marked `"scope": "server"` exercise compatibility
only the Ruby server keeps (RubyGems-syntax ranges stored by 0.2.x, client
versions passed outside SemVer).

| File | Suite | Scope | In → out |
|---|---|---|---|
| `resolution.json`, `guards_and_errors.json`, `legacy_env.json`, `permanent_flags.json` | `evaluation` | server | registry, environment, env vars → value, variant, reason, error code, deciding variable |
| `srm.json` | `srm` | server | exposure counts and weights (basis points) in; the sample ratio check out: status (`ok`, `mismatch`, `thin`), total, df, χ² (6 places) and p (compare with a relative tolerance of 1e-6). |
| `runtime/*.json` | `runtime` | server | stored rule, cohorts, memberships, context → evaluation and `rule_id`. `runtime/code_rules.json` adds rules declared in code (`registry.static_rules`, each with a `precedence`) and per-platform code defaults (`platform_default`). `runtime/exposures.json` adds the exposure ledger: cases may seed `exposures` (rows; `epoch` defaults to the rule's `exposure_epoch`), pick a `read` (`evaluate`, the default, or `peek`), and expect `expected.exposure` (`fresh`, `existing` or null) and `expected_exposures` (the flag's rows afterwards, any order). |
| `operations/write_path.json` | `operations` | server | operations applied in order → evaluations |
| `bucket_vectors.json` | `bucket_vectors` | server | salt, unit key, decision → bucket |
| `bucket_layouts.json` | `bucket_layouts` | server | version, salt, unit key, decision, ordered weights → bucket, value |
| `versions/version_ranges.json` | `version_ranges` | wire | version or build, neutral range → matched |
| `versions/legacy_ranges.json` | `legacy_ranges` | server | RubyGems range stored by 0.2.x → neutral translation; version → matched (as Gem::Requirement) |
| `wire/delivery.json`, `wire/delivery_metadata.json` | `delivery` | wire | registry, context, client → OFREP entries and ETag |
| `wire/client_state.json` | `client_state` | wire | OFREP payloads → what client code reads |
| `wire/client_status.json` | `client_status` | wire | recognised platforms, client registry, X-Client-* header values, today → `/client/status` payload |
| `upgrade/client_status_server.json` | `client_status` | server | the same, plus ENV pins and store lookups |
| `wire/manifest_check.json` | `manifest_check` | wire | committed manifest, current manifest, today → invalid, or ok / stale / breaking with removed wires, type changes, audiences made private |

## delivery.json: what the server sends

A server runs each case through its delivery builder (in the gem,
`StandardFlags::Delivery.build`) and compares the result with
`{ "flags": expected.flags, "metadata": { "version": expected.etag } }`. A
client library uses each expected body as a golden OFREP payload, for example
to check that its decoder accepts every one.

The rules:

- **Entries.** One entry per wire name of every flag exposed to the audience,
  aliases included. Every alias carries the same evaluation. Entries are
  ordered by `key`, which is the wire name, never the flag key.
- **Success entry.** `{ "key", "value", "reason", "variant" }`, plus
  `"metadata": { "applyAt": "live" | "launch" }` for a flag that declares
  `apply_at:` (`delivery_metadata.json`), and no `metadata` member otherwise. `value` is a
  boolean, or a string for modes and experiments. `reason` is one of STATIC,
  DEFAULT, TARGETING_MATCH, SPLIT, DISABLED, ENV_PIN or KILL_SWITCH.
  KILL_SWITCH is how a client tells "temporarily unavailable" from "not
  available".
- **Failure entry.** A flag whose evaluation failed is OFREP's
  evaluationFailure: `{ "key", "errorCode", "errorDetails" }`. `errorCode` is
  PARSE_ERROR, TARGETING_KEY_MISSING, INVALID_CONTEXT or GENERAL. There is no
  value, so the client uses its code default. One bad flag never breaks the
  others.
- **`min_client`.** The flag is withheld from a client whose platform is
  listed and whose version is below the minimum, or unknown (missing or
  unparseable). It is also withheld from a client with no platform. A
  platform the declaration doesn't list is unaffected. Version precedence is
  SemVer's, so `0.4.0-rc.1` is below `0.4.0`.
- **Deprecated static wires.** A tombstone's `serve` wires are sent with
  reason STATIC and variant `on`/`off` (booleans) or the string itself. They
  are sent through the `until` date, compared with today's date in UTC, and
  stop the day after. Every `serve` has an `until`. A client on a
  platform `until_clients` lists stops receiving them at that version. A
  client with an unknown version, or on a platform it doesn't list, keeps
  receiving them until `until`.
- **What never leaves the server.** Flag keys, rule IDs, env var names, unit
  keys and flags the audience isn't exposed to. No string in `never_on_wire`
  may appear anywhere in a payload.
- **ETag.** The ETag is the SHA-256, in lowercase hex, of the RFC 8785 (JCS)
  canonical JSON of `{"audience": <audience>, "flags": <entries>}`, encoded
  as UTF-8: object keys sorted, no whitespace. Strings may be non-ASCII
  (static values, mode values and variants are free text). They are written
  raw, with only the escapes JCS requires: `"` and `\`, the short forms
  `\b \f \n \r \t`, and other control characters as `\u00xx` in lowercase
  hex. DEL, U+2028 and `/` are left as they are. No numbers occur. A
  serialiser that escapes non-ASCII (Python's default `ensure_ascii`,
  Jackson's `ESCAPE_NON_ASCII`) computes a different ETag. The ETag depends only on what
  the client is told, never on a config revision. Two users who are told the
  same thing share an ETag, and two users told different things never do.
  `etag_same_as` and `etag_differs_from` name earlier cases.

## client_state.json: what a client reads

Each case starts with a fresh client that declares the wire keys it reads,
from the case's `declared` or else the file's:

```json
{ "type": "boolean" | "string", "default": <code default>, "values": [...]?, "ceiling": true? }
```

The case's `steps` then run in order. A step is one of:

- `payload`: an object, which the runner serialises however it likes.
  Payload cases stay well under the limits.
- `raw`: exact UTF-8 bytes, measured against `limits.max_bytes`.
- `not_modified`: a 304.

After each step, compare `accepted`, `version` and every declared key's read
`{ "state", "value", "reason" }`.

**Rejecting a payload.** A client rejects the whole payload, and keeps its
last good one and that payload's version, when any of these hold:

- it is larger than `max_bytes` (a payload of exactly `max_bytes` is
  accepted), or is not JSON (a byte-order mark or trailing bytes make it not
  JSON);
- it is not strict RFC 8259 JSON. Lenient parsers must be configured
  strictly: no unquoted literals (`tru`, `True`, `NaN`, `Infinity`), single
  quotes, unquoted keys, malformed numbers (`01`, `1.`, `-`), trailing
  commas, raw control characters (U+0000 to U+001F) inside strings,
  escapes other than `\" \\ \/ \b \f \n \r \t \uXXXX`, or a `\uXXXX`
  surrogate that isn't a high one (D800–DBFF) followed directly by a
  `\uXXXX` low one (DC00–DFFF). A lone or reversed surrogate is rejected,
  even by parsers that would otherwise accept it;
- it nests more than `max_nesting` containers. Every object and array
  counts, the top level being 1, so exactly `max_nesting` is accepted;
- the top level is not an object;
- `flags` is not an array, or has more than `max_flags` entries;
- an entry is not an object, or has no non-empty string `key`;
- two entries share a key;
- `metadata` is present and not an object.

Before any payload is accepted, every key reads `not_loaded`. Servers never
send an object with a repeated member name, so how a client reads one is not
pinned.

**Accepting a payload.** The client remembers `metadata.version` when it is
a string of 1 to 256 characters, every one printable ASCII other than a
space or a double quote (U+0021, U+0023 to U+007E: what an ETag may hold),
else null, and sends it quoted as If-None-Match next time. A version with
CR or LF, a space, `"` or a non-ASCII character is not kept, nor is an
empty one or one longer than 256 characters: a version is sent back in a
request header, and an oversized one could be refused by every proxy on
the way. Servers send far shorter versions (a digest). The same rule
applies to a version read back from a stored payload, and to an ETag
response header (neither is pinned by a case). A 304 changes nothing, even before any payload. Keys the client doesn't
declare are ignored.

**Reading a key.** An entry's value is *usable* when all of these hold:

- the entry exists;
- it has no `errorCode`, or one that is null;
- it has a `value`;
- the value has the declared type;
- for a string with `values`, the value is one of them.

The read is then:

- **Not usable:** `{ "state": "not_loaded", "value": default, "reason": null }`.
  A missing entry, an entry without a value (OFREP's code-default form), an
  errored entry and a value of the wrong type all mean the code default.
- **Usable boolean:** `state` is `on` or `off` and `value` is the server's
  value.
- **Usable string:** `state` is `loaded` and `value` is the server's value.
- **Ceiling:** a boolean declared `ceiling: true` can only be lowered by the
  server. The value is `default AND server value`. A server `true` against a
  `false` default reads `off`, with value false.
- **`reason`** is the entry's reason when the value read is the server's
  value and the reason is a string, else null.

When a fresh value applies, at launch or live, is the app's policy. It is not
part of this suite.

## client_status.json: upgrade status

A server takes the file's `client_platforms` as the platforms it
recognises, declares the file's `clients` (its client registry), takes the
case's `client` as the X-Client-Platform, X-Client-Version and
X-Client-Build header values, and answers `GET /client/status` for the
case's `group` (absent: the default group) on `today` (the case's, else the
file's), comparing the body with `expected`. A client library uses each
`expected` body as a golden payload for its upgrade-state parsing.

The rules:

- **The body.** Always the seven keys `status`, `platform`, `version`,
  `min_version`, `recommended`, `enforce_at` and `store_url`, with null for
  anything absent. Versions are canonical SemVer (`0.4` is sent as
  `0.4.0`; build metadata is dropped). `enforce_at` is a UTC date.
- **`unknown`.** No platform, a platform outside `client_platforms`
  (`platform` is then null), or no usable version (`version` null). An
  unknown build is never told to upgrade; the body still carries the
  platform's versions and store URL when the platform is known.
- **The minimum.** A client below `min_version` gets `upgrade_recommended`
  until `enforce_at` (the client's `since` plus `grace_days`) and
  `upgrade_required` from that day on. `enforce_at` is set whenever the
  version is below the minimum. Versions compare by SemVer precedence, with
  one exception: a prerelease of exactly the minimum (or recommended)
  release meets it (`0.4.0-rc.1` meets `0.4.0`), while a prerelease of an
  older release (`0.3.10-beta.1`) is below it.
- **Recommended.** At or above the minimum but below `recommended` is
  `upgrade_recommended` with no `enforce_at`. Anything else is `ok`.
- **Store ceiling.** `min_version` and `recommended` are never above the
  newest version known to be in the store (`available`): the body carries
  the capped values, and the comparison uses them.
- **Nothing declared.** A recognised platform with no client in the group
  is `ok`, with null versions.
- **A status a client doesn't know** (a future one) must be treated as
  `unknown`: never block on it.

`upgrade/client_status_server.json` (`"scope": "server"`) has the same shape
and adds what only a server has: `env_vars` (the
`STANDARD_FLAGS_CLIENT_<NAME>_*` break-glass pins, which beat the code and
any store lookup; a raised `_MIN_VERSION` needs `_SINCE`, and a pin is a raise unless every version meeting the code's minimum also meets it) and
`store_lookup` (client name => the version that client's lookup last
answered; null means no answer, so `available` applies; a lookup caps only
its own client). Clients skip it.
## manifest_check.json: when a manifest change breaks clients

The server's `standard_flags:manifest:check` and a client library's contract
check (the Kotlin library's Gradle task) run these cases, so they agree on
what breaks a shipped build. Each case has a `committed` manifest (the
baseline a client was built against), a `current` one and a `today` date
(the case's, else the file's), all in UTC. A case expecting `"status":
"invalid"` names the manifest (`committed` or `current`) a reader must
refuse, and expects nothing else. The manifests are version 2 and
validate against [`schema/manifest.schema.json`](schema/manifest.schema.json),
apart from the manifest an `invalid` case names.
The one case committing a version 1 manifest is `"scope": "server"`.

A wire is an (audience, wire name) pair. A manifest tells an audience a wire
in one of two ways:

- a flag lists the wire under its `audiences` for that audience. Its type is
  the flag's `type`;
- a tombstone lists it under `serve` for that audience. Its type is
  `boolean` for true or false and `string` for a string. It is still served
  while `today <= until`.

The rules:

- **Invalid manifests.** A reader refuses at least what the server's
  reader refuses (the `invalid` cases pin a sample):
  - text that isn't strict JSON (a trailing comma, say), and an object with
    a repeated member name (the server refuses one when its JSON parser
    reports it, as json 3.1 and later do);
  - a `version` that isn't the integer 2 (`2.0` included);
  - a missing `audiences`, `flags`, `tombstones` or `clients`
    (`{"version":2}` is not an empty manifest);
  - `audiences` that isn't an object, or an audience whose `public` isn't
    true or false;
  - `flags` or `tombstones` that isn't an array of objects, or an entry
    without a non-empty string `key`;
  - a flag whose `type` isn't `boolean` or `string`; whose `values` aren't
    at least two unique values of that type; whose `default` (or any value
    of a `default` object) or `final` isn't of that type; or whose
    `audiences` isn't an object of non-empty arrays of strings;
  - a date that isn't a calendar date (`2027-02-30`) in a tombstone's
    required `removed`, its `until`, a flag's `remove_by` or a client's
    `since`;
  - a tombstone `until` or `until_clients` without `serve`; a `serve` that
    isn't a non-empty object of objects, serves anything but true, false
    or a string, or comes without both `until` and `until_clients`;
  - `clients` that isn't an object of objects holding exactly the
    registry's fields, typed as the server writes them (`platform` a
    non-empty string; `group`, `min_version`, `recommended`, `available`
    and `store_url` a string or null; `grace` a whole number of days at
    least 0; `store_lookup` true or false);
  - a wire listed twice for one audience (by two flags, twice in one list,
    or by a flag and a tombstone).

  The rest of the schema (key and wire-name patterns, `kind`,
  `min_client`, members it doesn't list) describes what the server writes;
  a reader may refuse those too but isn't required to.
- **`stale`** is true when the two manifests differ as JSON values,
  compared structurally: object member order is ignored, array order (wires,
  values, flags, tombstones) is significant. The server task compares the
  committed file's text with what it would write instead, ignoring CRLF
  line endings and trailing newlines, which the fixture can't express.
- **`removed_wires`** lists every wire the committed manifest tells an
  audience (a static wire only while it is still served on `today`) that the
  current manifest neither exposes to that audience from a flag nor serves
  from a tombstone still serving on `today`. A deprecated wire whose `until`
  has passed may be removed. Moving a wire to another flag of the same type
  is not a removal. Moving it to another audience is.
- **`type_changes`** lists every wire both manifests tell the same audience
  whose type differs, with `from` and `to`. This includes a committed static
  wire whose `until` has passed: a wire name that comes back with another
  type is still a change.
- **`audiences_made_private`** lists every audience the committed manifest
  marks `public: true`, with at least one wire still served on `today`,
  that the current manifest marks `public: false`. Clients before sign-in
  lose all of its wires. An audience that disappears altogether shows up as
  removed wires instead.
- Lists are sorted by audience, then wire name. **`status`** is `breaking`
  when any list is non-empty, else `stale` when `stale` is true, else `ok`.

Flag keys, kinds, defaults, values, `min_client` and lifecycle dates only
make a manifest stale. Moving a deprecated wire's `until` earlier is a
warning in the server task, not a break; warnings aren't pinned here. Removed mode values and variants are not checked:
clients read unknown values as not usable (see `client_state.json`).

## versions/version_ranges.json

A version and a range in the neutral syntax, `matched` out; `build_cases`
do the same for build numbers. Also lists
`invalid_ranges` and `invalid_build_ranges`, which every implementation must
refuse. Precedence is
SemVer 2.0 §11. Compare numbers by length, then digit by digit, if your
language lacks big integers. A null version means "no client version" and
never matches. Ranges in RubyGems syntax (`~>`, commas) are not part of the
client contract: `legacy_ranges.json` is server-only.

A case with `"server_matched"` records where the Ruby server reads the same
input differently: for 0.2.2 compatibility it reads a client version that
isn't SemVer (`1.4.0.1`, `01.4.0`) through RubyGems when the range is one
RubyGems can also read (`>=0.0.0`). Only versions an app passes in a
context's client Hash reach that path; client headers drop a non-SemVer
version, so clients never see it. Clients use `matched` and ignore
`server_matched`.
