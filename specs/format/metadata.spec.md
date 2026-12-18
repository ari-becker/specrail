A metadata block records planning information about one section. It is
optional: a section without one is finished, present in the product, and can
be tested against. Metadata is TOML, the same format as `specrail.toml`.

---

# § 1 Placement

## § 1.1 Recognizing a block

specrail MUST treat a fenced code block whose info string is exactly `toml` as
a section's metadata block when it is the first non-blank content after the
section's heading. Any other fenced code block, including a later `toml`
block, MUST be treated as prose.

# § 2 TOML subset

Metadata blocks and `specrail.toml` share one deliberately small subset of
TOML v1.0, so that a single hand-written parser serves the whole tool.

## § 2.1 Supported syntax

specrail MUST accept documents made of blank lines, `#` comments, and
`key = value` lines where the key is a bare key and the value is a basic
string, a literal string, an integer, a boolean, a local date such as
`2027-06-29`, an offset date-time such as `2026-11-17T16:00:00Z`, or an array
of such values. An array MAY span several lines and MAY end with a trailing
comma.

## § 2.2 Unsupported syntax

specrail MUST report any TOML outside the supported subset as an error naming
the construct and its line. This includes tables, other than the arrays of
tables `specrail.toml` may hold, inline tables, dotted keys, quoted keys,
multi-line strings, floats, local times, and date-times without an offset,
which machines in different time zones would read differently.

## § 2.3 Duplicate keys

specrail MUST report a key that appears twice in one document as an error.

## § 2.4 Arrays of tables in specrail.toml

In `specrail.toml`, and nowhere else, specrail MUST also accept array of
tables headers, `[[<key>]]` with a bare key, each starting a table that holds
the `key = value` lines after it, up to the next header. The keys before the
first header belong to no table, and a key MAY appear once in each table. A
metadata block MUST report every table as an error.

## § 2.5 No comments in metadata blocks

check MUST report a comment inside a metadata block as an error, because
`specrail fmt` reorders keys and could not keep comments attached to them.
Extension keys can hold anything that would otherwise be a comment.

## § 2.6 Text that is not TOML

specrail MUST report as an error each statement of a document that is not
TOML at all, at the line and column where it stops being TOML, saying what
it found or expected there. A line after such a statement that cannot start
a statement, such as an item of an array that the statement opened, is part
of it.

# § 3 Keys

## § 3.1 Known keys

A metadata block MUST accept the keys `status` (a string), `due` (a local
date), `assigned` (a string), `assigned-until` (an offset date-time),
`dependencies` (an array of strings) and `platforms` (a non-empty array of
strings), and check MUST report a known key whose value has the wrong type as
an error.

## § 3.2 Extension keys

A metadata block MUST accept any key that starts with `x-`, with any supported
value, and specrail MUST NOT interpret it.

## § 3.3 Per-platform keys

A per-platform key says something of a section for one platform alone (see
[specs/format/platforms.spec.md](platforms.spec.md)). A metadata block MUST
accept a key made of `status`, `due`, `excluded`, `assigned` or
`assigned-until`, an `_`, and a platform name as
[specs/config.spec.md](../config.spec.md) defines one, such as `status_ios`.
check MUST report as an error one whose value has the wrong type: it takes the
type of the key it extends, and `excluded_<platform>` takes a string, the
reason the requirement cannot arise on that platform, which MUST NOT be empty
or only spaces and tabs.

## § 3.4 Keys with an underscore

No key specrail defines contains `_`, other than the per-platform keys, so a
key is read the same way with or without `specrail.toml`: by an editor, by
`specrail diff` reading an old revision, and by the hook reading a pushed
commit. specrail MUST read a key that contains `_` and does not start with
`x-` as a per-platform key, by splitting it at its `_`, without reading
`specrail.toml`, and check MUST report one whose parts do not make a
per-platform key as an unknown key.

## § 3.5 Unknown keys

check MUST report any other key than this spec and
[specs/cli/judge.spec.md](../cli/judge.spec.md) define as an error, so that a
misspelling such as `stauts` is caught.

# § 4 Status

A section's status says how far its work has come. A `planned` or
`in-progress` section is not built yet. An `unverified` section is built, but
no test proves it yet: a backfill of a product that already exists has many
of those, and the status keeps them apart from the work that is left to do.
A `done` section is built and has its tests. A section is **built** when its
effective status is `done` or `unverified`.

`unverified` clears itself. Once a test claims a section, check fails until
its status is removed, so the mark cannot outlive the gap it records.

## § 4.1 Status values

check MUST accept `planned`, `in-progress`, `unverified` and `done` as values
of `status`, and MUST report any other value as an error.

## § 4.2 Effective status

A section's effective status MUST be its own `status` when it has one,
otherwise the `status` of its nearest ancestor that has one, otherwise `done`.
An explicit `done` lets a finished section sit under an unfinished parent.

# § 5 Assignment

`assigned` names who is working on a section. Paired with `assigned-until`, it
is a claim that lapses on its own, so an agent that crashes or stalls stops
blocking the section without anyone cleaning up after it. Without
`assigned-until`, it is an open-ended assignment, typically to a person.
Agents make and give up claims with `specrail claim` and `specrail release`
(see [specs/cli/claim.spec.md](../cli/claim.spec.md)).

## § 5.1 Expiry needs an assignee

check MUST report an error when a metadata block has `assigned-until` but no
`assigned`.

## § 5.2 Per-platform expiry needs an assignee

check MUST report an error when a metadata block has
`assigned-until_<platform>` but no `assigned_<platform>` for the same
platform.

# § 6 Dependencies

Dependencies record that the work on one section waits on another. They are
scheduling information: `specrail context` lists them by heading, and check
keeps them pointing at real sections.

## § 6.1 Entry syntax

Each entry of `dependencies` MUST be a section in reference form,
`<path> § <number> <title>`, and check MUST report as an error an entry that
is not.

## § 6.2 Targets

check MUST report as errors dependency entries that are dangling or stale,
by the same rules as references (see
[specs/format/references.spec.md](references.spec.md)). Unlike references,
dependency entries MAY name parent sections.

## § 6.3 Built work does not wait on unbuilt work

check MUST report an error when a built section lists a dependency that is
not built, unless both have a scope: when a section whose effective status is
`done` or `unverified`, or which has a scope and a built cell, lists a
dependency whose effective status is `planned` or `in-progress`, or which has
a scope and no built cell. A section without a scope can only ask whether
what it waits on exists on some platform, so a server feature does not wait
for the last client to ship one it depends on.

## § 6.4 Dependencies between scopes

When a section and a dependency it lists both have a scope (see
[specs/format/platforms.spec.md](platforms.spec.md)), check MUST report an
error when a cell of the section is built and the dependency's cell for the
same platform is not, naming those platforms in one error for the entry. A
platform outside the dependency's scope has nothing to wait on.
