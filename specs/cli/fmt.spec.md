`specrail fmt` puts spec files into canonical form. When section numbers
change, it keeps every reference, citation and dependency entry pointing at
the same section. It never edits prose, except to rewrite a citation or a link
(see [specs/format/links.spec.md](../format/links.spec.md)). What this spec
says of references holds for citations too.

---

# § 1 Layout

## § 1.1 Heading spacing

fmt MUST write each section heading as its `#` characters, a space, `§`, a
space, the number, a space and the title, with no trailing whitespace.

## § 1.2 Missing separator

When a spec file without a separator has non-blank content before its first
section heading, fmt MUST insert a blank line and a `---` line directly before
that heading, which turns the content into the file's context.

## § 1.3 Empty context

fmt MUST remove a separator that has no non-blank content before it, unless
removing it would make a later `---` line the separator, which would turn the
sections above that line into context.

## § 1.4 Section sign

fmt MUST replace each `%` used as a section sign with `§`, both in the section
headings of the spec files it formats and in the reference lines and
dependency entries that name those files, changing nothing else on the line.

## § 1.5 Path separators

fmt MUST replace each `\` with `/` in the path of a reference or dependency
entry that names no spec file but, with that replacement, names one of the
spec files it formats, changing nothing else on the line.

# § 2 Renumbering

Section numbers follow position. An author or agent inserting a section gives
it any number and runs fmt; the new section and every section after it get
their correct numbers, and references follow along.

## § 2.1 Renumber by position

fmt MUST rewrite every section number to the number implied by the section's
position, as defined in
[specs/format/spec-files.spec.md](../format/spec-files.spec.md).

## § 2.2 Rewrite references

For every section whose heading fmt changes, fmt MUST rewrite each reference
and dependency entry in the project that matched the old number and title so
that it matches the new heading, changing nothing else on the line.

## § 2.3 Repair number drift

A section deleted by hand can share its title with a section elsewhere in
its file, and a reference that followed the title there would make a test
of the deleted requirement claim another one. So fmt follows a title only
within the parent that the entry's number points into. The parent's
position counts as well as its number as written, since fmt renumbers by
position, and an entry it would follow once the file is renumbered it
follows at once. An entry whose parent was renumbered too is left to check,
whose diagnostic shows the current heading, to be fixed by hand. fmt MUST
rewrite the number of a stale reference or dependency entry whose title
matches exactly one section in its spec file, so that it names that
section, when that section's parent is numbered, as written or by its
position, as the entry's number is without its last component, or when the
entry's number has one component and the section is top-level. fmt MUST
leave any other stale entry as it is, for check to report.

## § 2.4 Ambiguous headings

When a spec file has two sections with the same number and title, fmt MUST
NOT renumber that file or rewrite any reference to it, and MUST report an
error.

## § 2.5 Lines without a word

fmt MUST leave unchanged, byte for byte, a line that has a comment prefix and
`specrail:` but neither `verifies` nor `see` after it, even when the section
it names is renumbered. Whether such a line is a reference or a citation is
for its author to say, and check reports it until it says.

# § 3 Metadata blocks

## § 3.1 Placement

fmt MUST remove blank lines between a section heading and its metadata
block.

## § 3.2 Key order

fmt MUST order keys as `platforms`, `status`, `due`, `assigned`,
`assigned-until`, then the per-platform keys, platform by platform in the
order of the platforms' names, each platform's as `excluded`, `status`,
`due`, `assigned`, `assigned-until`, then `dependencies`, followed by
extension keys in their original order.

## § 3.3 Alignment

fmt MUST pad keys with spaces so that every `=` in a block is in the same
column, one space after the longest key.

## § 3.4 Values

fmt MUST write strings as basic (double-quoted) strings, `platforms` as an
array on one line, its names separated by a comma and a space, and
`dependencies` as a multi-line array with one entry per line, each indented
by two spaces and followed by a comma. fmt MUST preserve the values of
extension keys as written.

## § 3.5 Redundant metadata

fmt MUST remove a `status = "done"` or `status = "unverified"` entry from a
section whose effective status would be the same without it, and MUST remove
a metadata block left with no keys, unless the next non-blank content after
it is another `toml` fenced block, which removing it would turn into the
section's metadata block.

## § 3.6 Redundant platform statuses

fmt MUST remove a `status_<platform>` entry of `done` or `unverified` from a
section whose status for that platform alone, the nearest
`status_<platform>` above it or `done` when there is none, would be the same
without it, unless `specrail.toml` declares no platform of that name, so that
check still reports a misspelled one. A cell takes the less finished of that
status and the section's, so no cell changes either. fmt MUST NOT remove a
`platforms` entry, which keeps a section's scope when it moves.

# § 4 Operation

## § 4.1 Scope

`specrail fmt` with no arguments MUST format every spec file. Given paths of
spec files or directories, it MUST format only those spec files, but still
rewrite references and dependency entries naming them anywhere in the
project.

## § 4.2 Check mode

Given `--check`, fmt MUST write nothing, report each file it would change as
an error diagnostic, and exit with status 1 when any file would change.

## § 4.3 Untouched lines

fmt MUST leave every line it does not rewrite unchanged byte for byte,
including its line ending.

## § 4.4 Idempotence

Running fmt on its own output MUST change nothing.

## § 4.5 Unparseable files

fmt MUST NOT modify a spec file whose errors prevent it from building the
file's section tree or parsing a metadata block. It MUST report the file's
errors and exit with status 1.

## § 4.6 Diagnostic lines

fmt MUST print its diagnostics to stdout as diagnostic lines, sorted by path,
then line, then column.

## § 4.7 JSON output

Given `--check --json`, fmt MUST instead print a single JSON object holding a
`diagnostics` array with the same fields as `specrail check --json`, and a
`summary` object whose integer field `files` counts the files that would
change.

## § 4.8 Symbolic links

fmt MUST NOT follow symbolic links. Without `--check`, it MUST change nothing
and exit with status 2 when any part of the path of a file it would write,
below the project root, is a symbolic link.

## § 4.9 Failed writes

Without `--check`, fmt MUST write the new content of every file it changes
before it replaces any file. When it cannot write one, it MUST change nothing
and exit with status 2.
