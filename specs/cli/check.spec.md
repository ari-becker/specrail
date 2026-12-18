`specrail check` is the signal an agent hill-climbs against: while it fails,
the specs and the tests disagree, or a citation names a section that is not
there. It reads every spec file and scanned source file, and in one pass
reports every error the format specs define. It never runs tests.

---

# § 1 Coverage

## § 1.1 Uncovered leaves

check MUST report an error at the heading of each leaf without a scope whose
effective status is `done` and that no reference names.

## § 1.2 Unfinished leaves

check MUST NOT require references to a leaf whose effective status is
`planned`, `in-progress` or `unverified`. It MUST accept references to a
`planned` or `in-progress` leaf, so tests can be written before the code.

## § 1.3 References to unverified leaves

check MUST report as an error, at the reference, each reference to a leaf
without a scope whose effective status is `unverified`, saying to remove the
status now that a test verifies the leaf, and MUST NOT count the reference
toward the leaf's coverage. The error is what clears the status: it cannot
stay on a leaf that has its test.

## § 1.4 Uncovered cells

check MUST report an error at the heading of each leaf with a scope that has
`done` cells no reference covers, naming the leaf and those cells'
platforms.

## § 1.5 Cells a reference covers

A reference to a leaf with a scope MUST cover the leaf's cell for each
platform that the reference's file belongs to and that is in the leaf's
scope, so that a test shared by two platforms covers both. check MUST report
as an error a reference that covers none of the leaf's cells because its file
belongs only to platforms outside the leaf's scope, and as a warning one from
a file that belongs to no platform.

## § 1.6 Unverified cells

check MUST report as an error, at the reference, a reference that covers
cells whose status is `unverified`, naming their platforms and the keys to
change, and MUST NOT count it toward those cells, while still counting it
toward the leaf's other cells.

## § 1.7 Broad tests

A test that verifies many sections is hard to follow when one of them
changes, because nothing says which of its assertions belong to which
section. When `specrail.toml` sets `max_verifies_per_test`, check MUST report
a warning at the first reference of each reference group that holds more
references than it allows, giving both numbers and saying to split the test.

# § 2 Scope

## § 2.1 Whole project

`specrail check` with no arguments MUST report every error in the project in
one run, rather than stopping at the first.

## § 2.2 Selected specs

Given paths of spec files or directories under the spec root, check MUST
report only diagnostics located in those spec files, plus diagnostics for
references, citations and dependency entries that name sections in them.

# § 3 Report

check's output is its diagnostics. Unfinished work, and built work that no
test proves yet, stay visible in it without failing the build, and are listed
once per declaration rather than once per leaf, so a large planned subtree
costs one line.

## § 3.1 Diagnostic lines

check MUST print its diagnostics to stdout as diagnostic lines.

## § 3.2 Stable order

check MUST sort its diagnostics by path, then line, then column, so its output
is identical across runs on unchanged input.

## § 3.3 Unfinished work

check MUST print a note at the heading of each section whose own metadata
block sets `status` to `planned`, `in-progress` or `unverified`, giving the
status and any `due`, `assigned` and `assigned-until` values. Sections that
only inherit a status MUST NOT get a note.

## § 3.4 Unfinished work on a platform

check MUST give the note of a section, or give a section a note when its block
sets no such `status`, the work its own metadata block leaves on each
platform: each `status_<platform>` it sets to `planned`, `in-progress` or
`unverified`, and each `due_<platform>` and `assigned_<platform>` it sets
while the section's cell for that platform is not done, with the
`assigned-until_<platform>` of the claim. Sections that only inherit a
platform's status MUST NOT get a note for it, so a subtree planned on one
platform costs one line.

## § 3.5 Overdue work

A note for a section MUST say that the section, or its work on a platform, is
overdue once its `due` date, or that platform's `due_<platform>`, has ended
everywhere on Earth: at the end of that date in UTC−12, which is noon UTC on
the following day. Every machine then gives the same answer, whatever its
time zone.

## § 3.6 Expired claims

check MUST print a note at the heading of each section whose `assigned-until`,
or `assigned-until_<platform>`, is earlier than the current time, saying that
its claim, or its claim for that platform, has expired and naming the
assignee.

## § 3.7 Summary line

check MUST end its text output with one line giving the numbers of errors and
warnings, the number of covered `done` leaves out of all `done` leaves, and
the numbers of `planned`, `in-progress` and `unverified` leaves.

## § 3.8 JSON output

Given `--json`, check MUST instead print a single JSON object holding a
`diagnostics` array, in the same order as the text output, whose elements
have `path`, `line`, `column`, `severity` and `message` fields, and a `code`
field when they have a code
([specs/cli.spec.md § 3.2.3 Codes in JSON](../cli.spec.md#-323-codes-in-json)),
and a `summary` object.

## § 3.9 JSON summary

Given `--json`, the `summary` object MUST contain the integer fields `errors`,
`warnings`, `done_leaves`, `covered_leaves`, `planned_leaves`,
`in_progress_leaves` and `unverified_leaves`.

## § 3.10 Leaves with a scope in counts

check MUST count a leaf with a scope, in its summary line and its JSON
summary, as having the status of its least finished cell, and as covered
only when it is done and a reference covers each of its cells.

## § 3.11 Cells in JSON

Given `--json`, the `summary` object MUST also hold a `platforms` object,
with a member for each platform, named after it, holding the integer fields
`done_cells`, `covered_cells`, `planned_cells`, `in_progress_cells` and
`unverified_cells`, and the JSON object MUST also hold a `scoped_leaves`
array. Its elements MUST be the leaves with a scope, each with its `path`,
`number` and `title`, a `cells` array whose elements have the fields
`platform`, `status` and `references`, an array of the `path` and `line` of
each reference that counts toward the cell, and an `excluded` array whose
elements have the fields `platform` and `reason`, for each platform excluded
on the leaf or above it.

## § 3.12 Errors only

Given `--errors-only`, check MUST print only the diagnostics whose severity
is `error`, in text and in JSON, among them the warnings that
`--warnings-as-errors` or `warnings_as_errors` reports as errors. Its summary
line and JSON summary MUST still count every error, warning and leaf, and the
flag MUST NOT change the exit status.

# § 4 Exit status

## § 4.1 Pass and fail

check MUST exit with status 0 when it reports no errors and with status 1
otherwise. Warnings and notes, including overdue and expired-claim notes, MUST
NOT change the exit status, but for the warnings that
[§ 4.2 Warnings as errors](#-42-warnings-as-errors) and
[§ 4.3 Warnings the project makes errors](#-43-warnings-the-project-makes-errors)
report as errors.

## § 4.2 Warnings as errors

Given `--warnings-as-errors`, check MUST report every warning as an error,
count it among the errors, and exit with status 1 when there are any.

## § 4.3 Warnings the project makes errors

check MUST report as an error each warning whose code `warnings_as_errors`
lists
([specs/config.spec.md § 2.11 Warnings as errors](../config.spec.md#-211-warnings-as-errors)),
count it among the errors, and exit with status 1 when there are any, as
[§ 4.2 Warnings as errors](#-42-warnings-as-errors) does for every warning.
