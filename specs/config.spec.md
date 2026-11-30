`specrail.toml` marks the project root and names the spec root. It uses the
TOML subset described in `specs/format/metadata.spec.md`.

```toml
spec_root             = "specs"
include               = ["src/**", "docs/manual-qa.md"]
exclude               = ["src/vendor/**"]
claim_branch          = "main"
claim_max_hours       = 8
max_verifies_per_test = 3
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
name a directory inside the project root.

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
match itself.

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
reference group, which `specrail check` enforces with a warning. specrail
MUST exit with status 2 when it is present and is not a positive integer.

## § 2.9 Unknown keys

specrail MUST exit with status 2 when `specrail.toml` contains any other key.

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
