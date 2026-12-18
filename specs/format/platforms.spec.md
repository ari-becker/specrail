A product can ship on several platforms, such as the Android and iOS clients
of one app. A test that runs on Android proves a requirement only on Android,
so a requirement that every client must meet needs a test from each of them.
`specrail.toml` declares the platforms, the test files of each, and groups of
them (see [specs/config.spec.md](../config.spec.md)), and a section's metadata
says which of them its requirements must be verified on:

```toml
platforms        = ["clients"]
excluded_android = "Android has no menu bar"
status_windows   = "planned"
```

A section's **scope** is the set of platforms its requirements must be
verified on. A section with no `platforms` key on it or above it has no
scope, and follows the rules every section followed before platforms
existed, so a project that declares no platforms sees no change.

---

# § 1 Scope

A section's scope is worked out from the top of its file down, and starts
from its parent's scope. The first `platforms` key on the way down gives a
section its scope: the platforms it names, each group standing for its
members. A later one narrows the scope to the platforms it names, and can
name none that the scope above it lacks. An `excluded_<platform>` key takes
a platform out, for the section and everything below it. A section never widens the
scope above it: what a parent excludes, nothing below brings back, and a
parent's scope is the most its children can be asked for.

## § 1.1 Naming platforms

A `platforms` key MUST give its section, and every section below it, the
platforms it names as its scope, each group standing for its members, and
check MUST report as an error a name that `specrail.toml` does not declare.

## § 1.2 Narrowing

Under a section with a scope, a section's `platforms` MUST narrow its scope
to the platforms it names that are in its parent's scope, and check MUST
report as an error a platform it names that is not in its parent's scope,
and a group none of whose members is.

## § 1.3 Exclusions

A key `excluded_<platform>` MUST take that platform out of the scope of its
section and of every section below it, and check MUST report as an error one
whose platform is not in the section's scope without its own exclusions.

## § 1.4 Empty scope

check MUST report as an error, at the section, a section whose `platforms`
key or exclusions leave no platform in its scope, unless a name in its
`platforms` is reported already, and MUST NOT report it again at the
sections below it.

## § 1.5 Per-platform keys in scope

check MUST report as an error a per-platform key that names a group, or a
name that `specrail.toml` does not declare, and one, other than
`excluded_<platform>`, whose platform is not in the scope of the section that
carries it.

## § 1.6 Keys without a scope

check MUST report as an error each per-platform key, `excluded_<platform>`
among them, on a section that has no scope, saying to name its platforms with
a `platforms` key on it or above it.

# § 2 Cells

Each platform in a section's scope gives the section a cell: the section on
that platform, with a status and a coverage of its own. A leaf shipped on
three platforms and planned on a fourth has three done cells and a planned
one, and needs a test from each of the three.

A cell's status comes from two places: the section's effective status, which
every section has, and its status for that platform alone, the nearest
`status_<platform>` on it or above it. The cell takes the less finished of
the two, so a per-platform status can only hold a cell back, and no cell
becomes built without a key that says so.

## § 2.1 Cell status

The status of a section's cell for a platform MUST be the less finished, in
the order `planned`, `in-progress`, `unverified`, `done`, of the section's
effective status and the nearest `status_<platform>` on the section or above
it, which is `done` when there is none.

## § 2.2 Built and done with a scope

A section with a scope MUST count as built, wherever specrail asks whether a
section is built, when any of its cells is built, and MUST count as having the
status of its least finished cell wherever specrail counts sections by
status.

## § 2.3 Platform statuses that change nothing

A `status_<platform>` more finished than its section's effective status
changes nothing there, since the cell takes the less finished of the two: a
section planned with `status_android = "done"` stays planned on Android.
check MUST report such a key as a warning, saying to set the section's status
instead and plan each platform still behind.
