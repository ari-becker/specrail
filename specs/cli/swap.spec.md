`specrail swap` exchanges two sections, each with its subtree, in one
operation, and rewrites every reference and dependency entry to match. Where
`specrail mv` never overwrites a section, swap is how two sections trade
places. Sections are given in reference form, each quoted so it is a single
argument. What this spec says of references holds for citations too: swap
rewrites both the same way.

```sh
specrail swap 'specs/auth/login.spec.md § 2 Logout' \
              'specs/auth/login.spec.md § 3 Sessions'
```

---

# § 1 Sections

## § 1.1 Exchange

Given two sections in reference form, swap MUST put each section, with its
subtree and its title, where the other was, at the other's heading level. It
MUST renumber each file it changes by position, and rewrite every reference
and dependency entry naming a section whose heading changed.

## § 1.2 Across files

swap MUST exchange two sections in different spec files the same way as two
sections in one file.

## § 1.3 Sections must match

When either section does not exactly match a section, swap MUST change
nothing, print to stderr an error saying which one is stale or dangling, as
check would report it, and exit with status 1.

## § 1.4 Nested sections

swap MUST change nothing and exit with status 2 when both arguments name the
same section, or when one section lies inside the other's subtree.

## § 1.5 Status kept

swap MUST keep the effective status of every section it moves, as mv does:
when a moved section has no `status` of its own and its new place would give
it a different effective status, swap MUST write its effective status from
before the swap as its `status`, adding a metadata block when it has none.

## § 1.6 Cells kept

swap MUST keep the cells of every section it moves, refuse to lose cells
unless given `--drop-platforms`, and report what changes in them, as
[specs/cli/mv.spec.md](mv.spec.md) requires of mv.

# § 2 Safety

## § 2.1 Below the spec root

swap MUST change nothing and exit with status 2 when an argument is not a
section in reference form, or its path is absolute, contains a `..`
component, or does not lie below the spec root.

## § 2.2 Symbolic links

swap MUST NOT follow symbolic links. It MUST change nothing and exit with
status 2 when any part of the path of a file it would write, below the
project root, is a symbolic link.

## § 2.3 Unparseable files

swap MUST change nothing and exit with status 1 when a spec file it would
modify has errors that prevent building the file's section tree, or two
sections with the same number and title, which no name could tell apart, or
ends inside a fenced code block that is never closed, which a moved section
would carry along or bury, and MUST print the file's errors to stderr as
diagnostic lines.

## § 2.4 Failed writes

swap MUST write the new content of every file it changes before it replaces
any file. When it cannot write one, it MUST change nothing and exit with
status 2.

## § 2.5 Report

swap MUST print to stdout the new address of each section in reference form,
the first argument's first, one per line, then the path of each file it
modified, one per line, and MUST print its errors to stderr.

## § 2.6 Sections kept

swap MUST change nothing and exit with status 2 when a spec file it writes
would not read back with exactly the sections it planned, as when a `---` line
that was prose after one file's separator would become the separator of a
file without one.
