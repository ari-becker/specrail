`specrail rm` removes a section, with its subtree, or a spec file or a
directory of them, and renumbers what is left. It removes nothing that is
still named: while a reference, a citation or a dependency entry outside
what it would remove names a section in it, rm lists them and changes
nothing.

```sh
specrail rm 'specs/auth/login.spec.md § 1.1.3 Accept GitHub login'
specrail rm -r 'specs/auth/login.spec.md § 2 Legacy sessions'
specrail rm -r specs/auth/saml.spec.md
specrail rm -r specs/auth/legacy
```

A section deleted by hand leaves its names behind, and they do worse than
dangle. Once fmt renumbers the file, the section after it takes its number,
and check reports the names as stale, showing that section's heading: from
the specs alone, a deletion looks like a retitle. An agent fixing them may
point them at that section, and fmt itself repairs them to name another
section under the same parent with the deleted one's title. A test of a
requirement that is gone then claims to verify a different one, and check
passes.

So the tests go first. An agent removing a requirement deletes the tests
that verify only it, takes the reference out of each test that verifies
other sections too, and deals with the citations in the code that
implemented it. Then rm removes the section, renumbers the sections after
it, and rewrites everything that names them, as mv does. What this spec says
of references holds for citations too.

Sections are given in reference form, each quoted so it is a single
argument. Without `-r`, rm removes only a leaf, so a slip of the number
cannot take a whole subtree with it.

---

# § 1 Sections

## § 1.1 Remove a leaf

Given a leaf in reference form, rm MUST remove its heading, its metadata
block and its own prose, renumber its spec file by position, and rewrite
every reference and dependency entry naming a section whose heading
changed.

## § 1.2 Section must match

When the section given does not exactly match a section, rm MUST change
nothing, print to stderr an error saying that it is stale or dangling, and
exit with status 1.

## § 1.3 Parent sections

Without `-r` or `--recursive`, rm MUST change nothing and exit with status 2
when the section given has children, saying to give `-r`.

## § 1.4 Whole subtree

Given `-r` or `--recursive`, rm MUST remove the section together with every
section below it, at any depth.

## § 1.5 Only child

rm MUST change nothing and exit with status 1 when the section given is the
only child of its parent, which would become a leaf with prose that was
never written as a requirement, saying to remove the parent with `-r`
instead.

## § 1.6 Last section of a file

When rm removes every section of a spec file, it MUST also remove the
file's separator, leaving its context.

# § 2 Files and directories

A parent file and its directory are one unit, as they are for mv, so
removing either removes both. A spec file holds requirements, so removing
one takes `-r`, as removing a parent section does.

## § 2.1 Remove a spec file

Given the path of a spec file and `-r`, rm MUST delete the file, together
with the directory it is the parent file of when there is one.

## § 2.2 Remove a directory

Given a directory under the spec root and `-r`, rm MUST delete it, together
with its parent file when there is one.

## § 2.3 Paths take -r

Without `-r` or `--recursive`, rm MUST change nothing and exit with status 2
when given a path rather than a section, saying to give `-r`.

## § 2.4 Other files

A directory of specs can hold other files, such as the images a spec shows,
and git can bring back only those it tracks. rm MUST change nothing and exit
with status 2 when a directory it would delete holds a file that is not a
spec file, and MUST list those files.

## § 2.5 The spec root

rm MUST change nothing and exit with status 2 when given the spec root, or
`root.spec.md` in it.

## § 2.6 Empty directories

rm MUST delete each directory that its removals leave empty, up to but not
including the spec root.

# § 3 Names

Whatever names a section rm removes has to change first, by hand, because
only its author knows what the line should say instead. Names inside what
rm removes, such as a dependency between two of the sections, or a citation
in their prose, go with it.

## § 3.1 Names outside

rm MUST change nothing and exit with status 1 when a reference, citation or
dependency entry outside what it would remove names a section it would
remove, and MUST print each one to stderr as a diagnostic line.

## § 3.2 Stale names

rm MUST count as naming a section a reference, citation, dependency entry
or section link, in prose or in a reason, that matches no section, but whose
title is that section's and whose path is its file's, as written or with `/`
in place of each `\`, since fmt could otherwise repair it to name another
section of the same title.

## § 3.3 Claims

rm MUST change nothing and exit with status 1 when a section it would remove
has an assignment that has not expired: an `assigned`, or an
`assigned_<platform>`, without the matching `assigned-until`, or whose
matching `assigned-until` is later than the current time. The error MUST
name the section and the assignee.

## § 3.4 Nothing broken

When check reports no errors before rm, it MUST report none after it.

# § 4 Verdicts
```toml
dependencies = [
  "specs/cli/judge.spec.md § 4 The verdicts file",
]
```

`specrail judge` drops the lines of subjects that are gone on its next run,
and check ignores them until then. rm drops them itself, so that a removal
is one change, whole, with nothing left to tidy.

rm cannot find those lines by their keys. A key covers a subject's tests, and
the tests of what rm removes are gone before it runs, since it refuses while
anything names a section it would remove
([§ 3.1 Names outside](#-31-names-outside)). It finds them by the leaf each
line names instead, which judge brings up to date on every run. A line that
judge has not brought up to date since its leaf was retitled or moved stays,
as a line no subject has, until judge drops it.

## § 4.1 Removed verdicts

In a project that uses the judge, rm MUST remove from `specrail.verdicts`
each line whose leaf names a section that rm removes, as the section was
before the removal: its spec file's path, its number and its title. It MUST
NOT change the file's other lines.

## § 4.2 Newer formats

When the format line of `specrail.verdicts` names a format newer than the
newest it knows, rm MUST change nothing, print to stderr an error saying
that a newer release of specrail wrote the file, and exit with status 2.

# § 5 Safety

rm only takes lines out of the spec files it rewrites, and what is left
reads as it did, so unlike mv and swap it needs no check that a file it
writes reads back with the sections it planned.

## § 5.1 Below the spec root

rm MUST change nothing and exit with status 2 when a path it is given, on
its own or in reference form, is absolute, contains a `..` component, or
does not lie below the spec root.

## § 5.2 Symbolic links

rm MUST NOT follow symbolic links. It MUST change nothing and exit with
status 2 when any part of a path it would delete or write, below the
project root, is a symbolic link.

## § 5.3 Unparseable files

rm MUST change nothing and exit with status 1 when a spec file it would
modify or delete has errors that prevent building the file's section tree,
or ends inside a fenced code block that is never closed, since it could not
tell what the file holds, and MUST print the file's errors to stderr as
diagnostic lines.

## § 5.4 Failed writes

rm MUST write the new content of every file it changes before it deletes
any file. When it cannot write one, it MUST change nothing and exit with
status 2.

## § 5.5 Report

After a removal, rm MUST print to stdout, one per line, the path of each
file it wrote or deleted, and MUST print its errors to stderr.
