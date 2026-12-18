`specrail mv` is the refactoring command. It changes where a spec file or a
section lives, or what a section is called, and in the same operation
rewrites every reference and dependency entry to match. Sections are given in
reference form, each quoted so it is a single argument.

```sh
specrail mv specs/auth/login.spec.md specs/identity/login.spec.md
specrail mv 'specs/auth/login.spec.md § 1.1.1 Accept Google login' \
            'specs/auth/login.spec.md § 1.1.1 Accept Google sign-in'
specrail mv 'specs/auth/login.spec.md § 1.1.1 Accept Google login' \
            'specs/auth/sso.spec.md § 2.4 Accept Google login'
specrail mv 'specs/auth/login.spec.md § 1.1.1 Accept Google login' \
            --before 'specs/auth/login.spec.md § 1.1 Accept passwords'
```

mv never overwrites anything, a file or a section. `specrail swap` exchanges
two sections. What this spec says of references holds for citations too: mv
rewrites both the same way.

---

# § 1 Files and directories

A parent file and its directory are one unit, so moving either one moves
both.

## § 1.1 Move a spec file

Given two spec file paths, mv MUST move the file, together with the directory
it is the parent file of when there is one, and rewrite the path in every
reference and dependency entry that names a moved file.

## § 1.2 Move a directory

Given a directory under the spec root and a new path under the spec root, mv
MUST move the directory, together with its parent file when there is one, and
rewrite the path in every reference and dependency entry that names a moved
file.

## § 1.3 Existing destination

mv MUST change nothing and exit with status 2 when any destination path, for
the file or directory named or for the one moving with it, already exists.

## § 1.4 Root file

mv MUST move `root.spec.md` in the spec root as an ordinary file, never
together with the spec root.

# § 2 Sections

A section moves to a destination number that no section has yet, or next to
another section given with `--before` or `--after`. Destination numbers are
read against the destination file as it is before the move, the way the author
sees it. A section moved later under its own parent therefore ends up one
number lower than the destination: in a file with `§ 1` to `§ 3`, moving `§ 1`
to `§ 4` makes it `§ 3`.

## § 2.1 Source must match

When the source, or the section given to `--before` or `--after`, does not
exactly match a section, mv MUST change nothing, print to stderr an error
saying which one is stale or dangling, as check would report it, and exit
with status 1.

## § 2.2 Retitle

Given a destination with the same path and number as the source and a
different title, mv MUST change the section's title and rewrite every
reference and dependency entry naming it. It MUST NOT renumber any section,
even in a file numbered out of order, and MUST change nothing and exit with
status 2 when another section of the file has the same number and the new
title.

## § 2.3 Move a section

Given a destination with a different path or number, mv MUST remove the
section from the source file and insert it, with the destination's title,
after the last section under the destination number's parent. It MUST set the
heading levels of the moved sections to match their new depth, renumber both
files by position, and rewrite every reference and dependency entry naming a
section whose heading changed.

## § 2.4 Whole subtree

mv MUST move a section together with every section below it, at any depth,
keeping their order and nesting, and MUST rewrite each reference and
dependency entry that names any section in the moved subtree.

## § 2.5 Existing destination

mv MUST change nothing and exit with status 2 when a section other than the
source has the destination number in the destination file.

## § 2.6 Valid destination

mv MUST change nothing and exit with status 2 when the parent of the
destination number does not exist in the destination file, when the last
component of the destination number is more than one greater than the number
of that parent's children, or when the destination lies inside the subtree
being moved. It MUST count sections as they are before the move.

## § 2.7 Moving to a new file

mv MUST create a destination spec file that does not exist, provided the
destination number is `1`.

## § 2.8 Before and after

Given `--before <section>` or `--after <section>` instead of a destination,
mv MUST move the source section, with its subtree and its title, so that it
directly precedes that section, or directly follows that section's subtree,
at that section's heading level.

## § 2.9 Next to itself

mv MUST change nothing and exit with status 2 when the section given to
`--before` or `--after` is the source or lies inside the source's subtree.

## § 2.10 Status kept

A section without a `status` of its own inherits one from the sections above
it, so a done section moved under a planned parent would become planned, and
lose its test requirement, without anyone writing it. mv MUST keep the
effective status of every section it moves: when a moved section has no
`status` of its own and its new place would give it a different effective
status, mv MUST write its effective status from before the move as its
`status`, adding a metadata block when it has none.

## § 2.11 Cells kept

A section's scope and its status for each platform are inherited too (see
[specs/format/platforms.spec.md](../format/platforms.spec.md)). mv keeps the
cells of every section it moves.

### § 2.11.1 Scope kept

When its new place would change a moved section's scope, mv MUST write onto
it the `platforms` it inherited, as written, with an `excluded_<platform>`,
and the reason given for it, for each platform that list would add, or else
the platforms of its scope.

### § 2.11.2 Statuses kept

When its new place would change a moved section's status for a platform in
its scope, mv MUST write the `status_<platform>` it had.

## § 2.12 Lost cells

mv MUST change nothing and exit with status 2 when a section it moves would
lose cells, because its new place's scope lacks their platforms, unless given
`--drop-platforms`. Given it, mv MUST take out of each moved section the
per-platform keys that name a platform it loses, and the names in its
`platforms` that would stand for no platform there, and MUST still change
nothing and exit with status 2 when a section would lose every cell.

## § 2.13 Changed cells

A section without a scope moved under one MUST take that scope, gaining a
cell for each of its platforms. mv MUST take out of a moved section an
`excluded_<platform>`, or a name in its `platforms`, that its new place gives
nothing to exclude or name, which check would report there. mv MUST print to
stderr, once it has moved them, a line for each moved section that gains or
loses cells, or loses an exclusion, naming the section by its new address,
and the platforms.

# § 3 Paths

Every path mv is given, on its own or in reference form, is relative to the
project root. Splitting a large spec file into smaller ones usually means
moving sections into spec files, and directories, that do not exist yet.

## § 3.1 Missing directories

mv MUST create each missing directory on the destination path of a file or
directory it moves, and of a spec file it creates.

## § 3.2 Below the spec root

mv MUST change nothing and exit with status 2 when a path it is given is
absolute, contains a `..` component, or does not lie below the spec root.

## § 3.3 Symbolic links

mv MUST NOT follow symbolic links. It MUST change nothing and exit with status
2 when any part of a path it would move, create or write, below the project
root, is a symbolic link.

## § 3.4 Nested projects

mv MUST change nothing and exit with status 2 when the destination it is given
lies in a nested project, as [specs/config.spec.md](../config.spec.md) defines
one. The project does not read a nested project's files, so what mv put there
would drop out of the project, and every reference to it would dangle.

# § 4 Safety

## § 4.1 Unparseable files

mv MUST change nothing and exit with status 1 when a spec file it would modify
has errors that prevent building the file's section tree, or two sections
with the same number and title, which no name could tell apart, or ends
inside a fenced code block that is never closed, which a moved section would
carry along or bury, and MUST print the file's errors to stderr as diagnostic
lines.

## § 4.2 Report

After moving or retitling a section, mv MUST print the section's new address
in reference form to stdout on the first line. It MUST then print to stdout,
one per line, the new path of each file it wrote or moved, including every
file that moved with its directory, whether or not specrail reads it. It MUST
print its errors to stderr. When it cannot list the files in a directory it
would move, mv MUST change nothing and exit with status 2.

## § 4.3 Failed writes

mv MUST write the new content of every file it changes before it moves or
replaces any file. When it cannot write one, it MUST change nothing and exit
with status 2.

## § 4.4 Sections kept

mv MUST change nothing and exit with status 2 when a spec file it writes
would not read back with exactly the sections it planned, as when a `---` line
that was prose after one file's separator would become the separator of a
file without one.
