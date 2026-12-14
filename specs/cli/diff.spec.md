`specrail diff` shows how the specs changed since a git revision, section by
section rather than line by line. A line diff of a spec change is mostly
renumbered headings and rewritten references; a reviewer wants to see which
requirements were added, removed, retitled or moved, which were reworded,
and which changed status. A merge that dropped planned sections shows up as
their removal.

```sh
specrail diff main
specrail diff HEAD~3 specs/auth/
```

```
specs/auth/login.spec.md § 1.2 Accept passkeys: added (planned)
specs/auth/login.spec.md § 1.3 Accept Google login: retitled from 'Accept Google', renumbered from § 1.2
specs/auth/login.spec.md § 1.4 Accept SSO login: renumbered from § 1.3, status planned -> in-progress
specs/auth/old.spec.md § 2 Logout: removed (planned)
specs/auth/sessions.spec.md § 2.1 Create session: moved from specs/auth/login.spec.md § 3.1
```

diff matches each section of the revision to at most one section of the
working tree, by rules fixed below and applied in order, and reports every
section no rule matches as removed or added. It never guesses: two sections
that only look alike are reported as one removed and one added. It is loud
on purpose: every section whose address changed gets a line, so that
anything that names a section by its number, a mention in the middle of a
sentence included, can be checked against what moved.

---

# § 1 Arguments

## § 1.1 Revision

`specrail diff <revision>` MUST compare the spec files of the commit that git
resolves `<revision>` to with the spec files of the working tree, and MUST
exit with status 2, printing git's reason to stderr, when git cannot resolve
`<revision>` to a commit.

## § 1.2 Selected specs

Given paths of spec files or directories after the revision, diff MUST
report only the sections whose spec file is at or under one of them, on the
side whose address the section's line gives, and MUST exit with status 2
when a path names no spec file on either side.

## § 1.3 The revision's spec files

diff MUST read the revision's spec files from git objects, without checking
anything out, as the files under the spec root that the working tree's
`specrail.toml` names whose names end in `.spec.md`, leaving out the files of
nested projects as [specs/config.spec.md](../config.spec.md) defines them.

## § 1.4 Unparseable files

When a spec file on either side has errors that prevent building its
section tree or reading its metadata blocks, which fmt leaves alone for the
same reason, diff MUST print a line to stderr naming the file and the side,
leave the file's path out of both sides, and compare the rest. Other errors
in the revision's spec files MUST NOT be reported.

# § 2 Matching

Each rule matches sections that earlier rules left unmatched. A section's own
prose is compared as written, citation lines included, after trimming the
blank lines and whitespace at its ends, and with its links read as
[specs/format/links.spec.md § 7.6 diff](../format/links.spec.md#-76-diff)
says.

## § 2.1 Same file and title

diff MUST first match each section to a section in the spec file at the same
path with the same title. When a title occurs more than once in a file on
either side, it MUST pair the occurrences in document order, and leave the
extra ones unmatched.

## § 2.2 Same prose

diff MUST then match two sections whose own prose is not empty and is
identical, when no other unmatched section on either side has that prose.
This finds a section that was retitled, or retitled and moved, without a
change to its words.

## § 2.3 Same title elsewhere

diff MUST then match two sections in different spec files that have the
same title, when no other unmatched section on either side has that title.
This finds a section that moved to another file and was reworded on the
way.

## § 2.4 Unmatched sections

diff MUST report a section of the revision that no rule matched as removed,
and a section of the working tree that no rule matched as added, each with
its effective status, so that a dropped `planned` section is seen as one.

# § 3 Changes

A matched pair is reported only for what changed in it, and a pair in which
nothing changed is not reported at all. A section's address is part of what
can change: its number changes when sections before it come or go, and a
citation of it then changes too, so both are reported.

## § 3.1 Retitled

diff MUST report a matched pair whose titles differ as retitled, giving the
old title.

## § 3.2 Moved

diff MUST report a matched pair as moved, giving the old path and number,
when its parent sections are not a matched pair: when the old section's
parent is matched to a section other than the new section's parent, when
only one of the two has a parent, or when neither has one and their spec
files differ. A subtree that moved together is therefore reported once, at
its top.

## § 3.3 Renumbered

diff MUST report a matched pair that is not reported as moved, but whose
number or spec file differs, as renumbered, giving the old number, and the
old path too when it differs, as for a section that moved to another file
with its parent.

## § 3.4 Reworded

diff MUST report a matched pair whose own prose differs as reworded, a
citation line that fmt rewrote included. A change to a metadata block alone
MUST NOT be reported as a rewording.

## § 3.5 Status changed

diff MUST report a status change, giving both statuses, for a matched pair
whose effective statuses differ when either section sets its own `status`.
A section that only inherits a status MUST NOT be reported for it, so a
status changed on a parent is one line, as in check's notes.

## § 3.6 Several changes

diff MUST report all the changes of a matched pair on one line.

# § 4 Output

## § 4.1 Change lines

diff MUST print to stdout one line per reported section, of the form
`<path> § <number> <title>: <change>[, <change>...]`, naming the section as it
is in the working tree, or as it was in the revision when it was removed.
The changes MUST be written `added (<status>)`, `removed (<status>)`,
`retitled from '<title>'`, `moved from <path> § <number>`,
`renumbered from § <number>` or `renumbered from <path> § <number>`,
`reworded` and `status <old> -> <new>`, in that order.

## § 4.2 Order

diff MUST sort its lines by path, and then by section number, compared
component by component, putting a removed section before another section
with the same address.

## § 4.3 JSON output

Given `--json`, diff MUST instead print a single JSON object holding a
`sections` array, in the same order as the lines, whose elements have a
`changes` array of the words `added`, `removed`, `retitled`, `moved`,
`renumbered`, `reworded` and `status`, and an `old` object, a `new` object
or both, each
with the `path`, `number`, `title`, `status` and `declared` fields of the
section on that side: `status` is its effective status, and `declared` its
own `status`, or null.

## § 4.4 Exit status

diff MUST exit with status 0 when it compared the two sides, whether or not
anything changed, and MUST print its errors to stderr.
