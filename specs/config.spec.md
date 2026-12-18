`specrail.toml` marks the project root and names the spec root. It uses the
TOML subset described in
[specs/format/metadata.spec.md](format/metadata.spec.md).

```toml
spec_root             = "specs"
include               = ["src/**", "docs/manual-qa.md"]
exclude               = ["src/vendor/**"]
claim_branch          = "main"
claim_max_hours       = 8
max_verifies_per_test = 3
warnings_as_errors    = ["broad-test"]
```

---

# § 1 Project root

## § 1.1 Finding the project root

specrail MUST use as the project root the nearest directory containing a file
named `specrail.toml`, starting at the working directory and moving up through
its parents.

## § 1.2 No project root

When no such directory exists, every command except `init`, `skill`, `lsp`,
`hook pre-receive` and `--help` MUST exit with status 2 and print to stderr an
error suggesting `specrail init`. The language server finds the project root
from the workspace instead.

# § 2 Keys

## § 2.1 Spec root

`spec_root` names the spec root relative to the project root. specrail MUST
exit with status 2 when `spec_root` is missing, is not a string, or does not
name a directory inside the project root. A symbolic link is none, and what
is below one is not inside the project root, wherever the link points: git
lists the link and nothing below it, so a project with such a spec root would
pass with no specs at all.

## § 2.2 Exclude patterns

`exclude` is an optional array of glob patterns relative to the project root.
specrail MUST NOT scan a file for references or citations when its path
matches any of them.

## § 2.3 Include patterns

`include` is an optional array of glob patterns relative to the project
root. When it is present, specrail MUST scan a file outside the spec root
for references and citations only when its path matches at least one of its
patterns and none of the `exclude` patterns, so that an empty array scans
nothing. When it is absent, every file outside the spec root that `exclude`
leaves is scanned. Globs have no negation, so `include` is how one file of
a directory can count while the rest do not. Spec files are always read.

## § 2.4 Glob syntax

In an `include` or `exclude` pattern, `*` MUST match any run of characters
other than `/`, `**` MUST match any run of characters including `/`, `?`
MUST match one character other than `/`, and every other character MUST
match itself. A `**/` at the start of a pattern or after a `/` MUST also
match no directory at all, as it does in git, so that `**/*.md` matches
`notes.md` as well as `a/b/notes.md`, and `src/**/x.zig` matches
`src/x.zig`. Any other `**` keeps its meaning, so that `src/**_windows.zig`
matches `src/a_windows.zig` and `src/x/y/a_windows.zig` alike.

## § 2.5 Claim branch

`claim_branch` is an optional string naming the branch that claims are pushed
to. specrail MUST use `main` when it is absent.

## § 2.6 Claim remote

`claim_remote` is an optional string naming the git remote that claims are
pushed to. specrail MUST use `origin` when it is absent.

## § 2.7 Maximum claim duration

`claim_max_hours` is an optional cap on how far ahead a claim's
`assigned-until` can be. specrail MUST exit with status 2 when it is present
and is not a positive integer.

## § 2.8 Maximum references per test

`max_verifies_per_test` is an optional cap on the references in one
reference group, which `specrail check` enforces with a warning, whose code
is `broad-test`. specrail
MUST exit with status 2 when it is present and is not a positive integer.

## § 2.9 Platforms

A product can ship on several platforms, such as the Android and iOS clients
of one app, and a requirement that each of them must meet needs a test on
each. `[[platforms]]` entries name the platforms, the test files that verify
each, and groups of platforms that a section can name at once (see
[specs/format/platforms.spec.md](format/platforms.spec.md)).

```toml
[[platforms]]
name    = "android"
include = ["clients/android/app/src/androidTest/**"]

[[platforms]]
name    = "ios"
include = ["clients/ios/Tests/**"]
exclude = ["clients/ios/Tests/Fixtures/**"]

[[platforms]]
name    = "mobile"
members = ["android", "ios"]
```

TOML gives every key after a header to that header's table, so the other
keys of `specrail.toml` go before its first `[[platforms]]`.

### § 2.9.1 Platforms and groups

Each `[[platforms]]` entry MUST have a `name` and exactly one of `include` and
`members`. An entry with `include` is a platform, and MAY also have
`exclude`; an entry with `members` is a group. specrail MUST exit with status
2 when an entry has both `include` and `members`, or neither, or `exclude`
without `include`.

### § 2.9.2 Platform names

A `name` MUST be a non-empty string of lowercase ASCII letters, digits and
`-`, so that it can follow the `_` in a metadata key, and specrail MUST exit
with status 2 for any other name, and for a name two entries share.

### § 2.9.3 Group members

`members` MUST be a non-empty array of the names of platforms that
`specrail.toml` declares, before or after the group, and specrail MUST exit
with status 2 when it is empty, or names a group or anything undeclared.

### § 2.9.4 Platform files

A file MUST belong to each platform whose `include` patterns match its path
and whose `exclude` patterns do not, with the glob syntax of the top-level
`include` and `exclude` keys. A file MAY belong to several platforms, as a
test shared by two clients does, or to none.

### § 2.9.5 Platform order

specrail MUST list platforms, wherever its output lists them, in the order
`specrail.toml` declares them.

### § 2.9.6 Entry keys

specrail MUST exit with status 2 when a `[[platforms]]` entry has a key other
than `name`, `include`, `exclude` and `members`, and the error MUST say that
the keys of `specrail.toml` itself go before its first `[[platforms]]`.

## § 2.10 Unknown keys

specrail MUST exit with status 2 when `specrail.toml` contains any other key
than this spec, [specs/cli/judge.spec.md](cli/judge.spec.md) and
[specs/format/links.spec.md](format/links.spec.md) define, or an array of
tables other than `[[platforms]]`.

## § 2.11 Warnings as errors

`warnings_as_errors` is an optional array of the codes of warnings
([specs/cli.spec.md § 3.2 Diagnostic codes](cli.spec.md#-32-diagnostic-codes)):
the warnings that check reports as errors in the project. It enforces the
warnings that a project cares about wherever check runs, the language server
included, where `--warnings-as-errors` enforces every warning, and only where
it is given. A warning that a later release adds stays a warning until the
project lists its code. specrail MUST exit with status 2 when
`warnings_as_errors` is present and is not an array of strings, or holds a
string that is not the code of a warning, and the error MUST list the codes
of the warnings.

# § 3 File scan

git already knows which files belong to the project, so specrail asks git
instead of reimplementing ignore rules.

## § 3.1 Listed files

specrail MUST consider exactly the files that
`git ls-files --cached --others --exclude-standard` lists when run in the
project root and that exist on disk: tracked files plus untracked files that
are not ignored.

## § 3.2 Nested projects

A directory below the project root is the root of a nested project when the
listed files include a `specrail.toml` in it. A nested project's references
name spec files relative to its own root, so reading them against this
project's specs would report them as dangling, or worse, let them cover a
section of this project that happens to share a path and a heading. specrail
MUST leave out of the file scan every listed file in a nested project's root
and below it, spec files included, wherever the nested project lies, the spec
root included. It MUST tell which directories are nested projects from the
listed paths alone. Each project is checked by running specrail in it.

## § 3.3 Without git

When the project root is not in a git work tree, or `git` cannot be run,
specrail MUST exit with status 2 and print the reason to stderr.
