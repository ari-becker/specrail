---
name: specrail
description: Use in any repository with a specrail.toml. Its requirements live in numbered sections of *.spec.md files, and tests claim the requirements they verify with `specrail: verifies` comment lines. Use it to work on a requirement, write tests that reference it, run `specrail check`, or write and edit specs.
---

# specrail

The requirements of this project live in specs: Markdown files ending in
`.spec.md` under the spec root that `specrail.toml` names (usually `specs/`).
Each requirement is a numbered leaf section, such as
`§ 1.1.2 Accept password login`. A test claims the leaf it verifies with a
one-line reference comment, anything else that names a section cites it with
a one-line citation, and `specrail check` fails until every finished leaf is
claimed by a test and every reference and citation still matches the heading
it names.

## Working on a section

1. Run `specrail context <path> § <number>` and read what it prints: the
   context of every spec file above the section, the section's ancestors, the
   section with its subsections, its dependencies, and the tests that already
   verify it, each with the other sections it also verifies. Given only a
   spec file, it prints an outline instead.
2. Implement the section.
3. Write tests. Above each test, add one comment line for each leaf it
   verifies, of the form `// specrail: verifies <path> § <number> <title>`,
   with the path relative to the project root and the number and title copied
   exactly from the heading. Use the comment marker of the file's language,
   such as `//`, `#`, `--`, `;`, `%`, `/*` or `<!--`. Nothing but the comment
   marker may come before `specrail:` on the line. Put a test's reference
   lines together, directly above it, with nothing between them: specrail
   reads references on consecutive lines as the references of one test.
   If the section has a scope, from a `platforms` key on it or above it,
   each platform in it needs its own test: a test counts for the platforms
   whose test files, as `specrail.toml` declares them, include its file, so
   write it where that platform's tests live. A test in a file that two
   platforms share counts for both.
4. Wherever else you name a section in code or documentation, write the
   same line with `see` in place of `verifies`: in a comment on the code that
   implements it, or in a page of documentation. That is a citation. check
   keeps it matching the heading, and fmt and mv keep it up to date, but it
   never counts as a test. A citation may name a parent section. A line with
   neither word is an error.
5. In a spec's prose, name a section with a link whose text is its number
   and title, `[§ 1.2 Title]` for a section of the same file and
   `[specs/auth/login.spec.md § 1.2 Title]` for another file's, and a spec
   file with a link whose text is its path, `[specs/auth/login.spec.md]`.
   Leave out the target, the part in parentheses: `specrail fmt` writes it,
   and keeps it right. A section number or a spec file's path anywhere else
   in a spec's prose is an error; an example that names nothing goes in a
   code span. The reason that `excluded_<platform>` or `unjudged` gives in a
   metadata block names sections and spec files the same way, but its links
   have no target, and fmt adds none.
6. When the section is finished, remove its `status`, or the status it
   inherits from an ancestor, so that it counts as done. When it is finished
   on one platform of its scope, remove its `status_<platform>` instead, or
   set it to `done` when the section inherits one.
7. Run `specrail check` and fix what it reports, until it passes.

Before splitting, moving or removing a section, look at which other sections
its tests also verify, as `specrail context` lists them: such a test may need
splitting along with the section, so that its reference lines still say what
it verifies.

After adding or removing sections, run `specrail fmt`. It renumbers sections by
position and rewrites every reference, citation and dependency entry that names
a renumbered section, so never renumber by hand. It also normalizes headings
and metadata blocks. To retitle or move a section, or to move a spec file or a
directory of specs, use `specrail mv`, giving sections in reference form, each
quoted as one argument: it rewrites every reference, citation and dependency
entry to match. A section can be pasted from any reference or citation, word
and all. mv never overwrites a section, so a destination number must be the
next free one under its parent. To put a section among others, use
`specrail mv` with `--before` or `--after` and the section it should precede
or follow; to exchange two sections, use `specrail swap`. Both keep each
moved section's status, writing it into the section's metadata block where
its new parent would give it another. `specrail check`
reports a reference that nothing matches as dangling, and one where only the
number or only the title still matches as stale, and shows the current
headings.

To remove a section, use `specrail rm`, and `specrail rm -r` for a section
with sections below it, a spec file or a directory of specs. First delete the
tests that verify only what goes, take the reference out of each test that
verifies other sections too, and change or remove each citation and
dependency entry that names it: rm refuses, listing them, while anything
outside what it removes names a section in it. Then it renumbers what is left
and rewrites what names a renumbered section.

A stale reference has not always just drifted. When a section is removed by
hand and the sections after it are renumbered, the heading at its number is
another requirement, which the test was never written for. Before changing a
stale line to name a heading that check shows, read that section and make sure
the test proves it. If it does not, remove the reference, and the test too
when it verifies nothing else.

To review a change to the specs, run `specrail diff <revision>`: it prints
one line for each section that was added, removed, retitled, moved,
renumbered, reworded or changed status since that revision.

To find everything that names a section, search for its address, as in
`rg 'login.spec.md § 1.1.2'`. `rg 'specrail: verifies specs/auth/'` finds the
tests of a directory of specs, and `rg 'specrail: see '` finds citations. If
you cannot type `§`, write `%` instead in specs, references and citations,
and use `.` for it in an `rg` pattern.

## The judge

In a project whose `specrail.toml` names a `judge_provider`, a model judges
whether the tests that claim each finished leaf still check what its
requirements say, and `specrail check` holds the project to its verdicts:

- `has no verdict`: the leaf, the specs above it, or its tests changed since
  they were judged. Once your tests and specs are done, run
  `specrail judge`, which asks only about what changed, and commit
  `specrail.verdicts` with them. It reads the API key from the provider's
  own variable, such as `GEMINI_API_KEY`.
- `is in doubt`: the judge is not sure that the tests check that
  requirement. Make a test check it plainly: in the test's own lines, not
  in a helper or a fixture the test only names, and in a test of its own
  when it was checked in passing among other requirements. Or, when the
  requirement is hard to read, word it more clearly. Then run
  `specrail judge` again.
- `keeps the verdict that ... gave`: a warning. The project moved to
  another model, which doubts the requirement, and the verdict of an older
  one, which passed it, stands in for now. It is a doubt all the same:
  settle it as one when you work on that leaf.

Never run `specrail judge --accept`, and never add `unjudged` to a section:
accepting a verdict and exempting a section are for the people who review
your work.

## Claims

A claim keeps agents that work from the same specs in parallel from building
the same thing twice. It is an `assigned` and an `assigned-until` in a
section's metadata block, pushed straight to the claim branch, which is `main`
unless `specrail.toml` names another.

Claim sections only when the `SPECRAIL_ASSIGNEE` environment variable is set,
or when your user or operator asks you to. Otherwise, do not claim at all.
`specrail claim` and `specrail release` take your name from
`SPECRAIL_ASSIGNEE`, or from `--as <name>`.

If you claim:

1. Before working on a section, run
   `specrail claim '<path> § <number> <title>' --for <duration>`, with a
   duration such as `90m` or `2h`. It prints a commit id and the claim's
   expiry. If someone else holds the section, or a section above or below it,
   claim fails and names them: choose other work.
2. Start your work branch from the commit that claim printed, as in
   `git switch -c <branch> <commit>`.
3. Before the claim expires, run the same `specrail claim` again to renew it.
4. In the change that finishes the work, remove the section's `assigned` and
   `assigned-until` along with its `status`. If you give up instead, run
   `specrail release '<path> § <number> <title>'`.

On a section with a scope, claim only the platform you build it on, with
`--platform <name>` on `specrail claim` and `specrail release`. Claims on
other platforms do not keep you off, and yours keeps no one off theirs, but a
claim on the whole section is kept off by any of them. Finish such a claim by
removing the section's `assigned_<platform>` and `assigned-until_<platform>`.

Someone holds a section while its `assigned-until` is in the future, or when
it has an `assigned` with no `assigned-until`. `specrail context` shows the
metadata blocks of the section, its ancestors and its subsections. If you do
not claim and a section you are about to work on is held by someone else,
point the claim out to your user before starting.

## Reading specrail check

Each problem is one line: `path:line:column: severity: message [code]`. The
code names the kind of problem, and https://specrail.dev/docs/reference/codes/
explains each, and how to settle it. Errors fail the check. Warnings and
notes do not, unless `--warnings-as-errors` is given, or the project lists
the warning's code in `warnings_as_errors` in `specrail.toml`.
Notes list unfinished work: the sections marked `planned`, `in-progress` or
`unverified`, with their due dates and assignees, and the work left on each
platform, as in `on windows: planned`. For a section with a scope, check
names the platforms whose tests are missing, as in `is not covered on ios`. Where they bury the errors,
`--errors-only` prints only the errors; the summary line still counts
everything. `--json` prints one JSON object instead.
When `specrail.toml` sets `max_verifies_per_test`, check warns at each test
whose reference lines name more sections than that. Split such a test into
tests that each verify fewer sections; never separate its reference lines or
remove references to get under the limit.
Given spec files or directories, check reports only on those, and on the
references, citations and dependency entries that name them.

## The spec format

- A spec file has context first, then a line holding only `---` after a blank
  line, then numbered sections. A file with no sections needs no separator.
- A section heading is `#` characters, `§`, a number and a title. The number
  of `#` characters equals the number's depth: `# § 1 Login`,
  `## § 1.1 Providers`, `### § 1.1.1 Accept Google login`. Numbers follow
  position: top-level sections are 1, 2, 3, and so on, and the children of
  1.2 are 1.2.1, 1.2.2, and so on.
- Requirements live only in leaves, the sections without children, and are
  stated with the uppercase keywords of RFC 2119: MUST, MUST NOT, SHOULD,
  SHOULD NOT, MAY, REQUIRED and OPTIONAL. Context and the prose of parent
  sections explain, and never use those keywords in uppercase. A finished
  leaf without a keyword is an error, and an unfinished one a warning.
- A spec file `auth.spec.md` beside a directory `auth/` is that directory's
  parent file: its context applies to every spec under `auth/`. The spec
  root's `root.spec.md` applies to every spec.
- A metadata block is a fenced `toml` block directly after a heading:

  ```toml
  status       = "planned"
  due          = 2027-06-29
  assigned     = "someone"
  dependencies = [
    "specs/auth/sessions.spec.md § 2.1 Create session",
  ]
  ```

  `status` is `planned`, `in-progress`, `unverified` or `done`, and children
  inherit it. A section with no status, on itself or above it, is done, and a
  done leaf needs a test. `unverified` marks work that is built but has no
  test yet, as in a backfill of an existing product: it needs no test, and
  once you write one, check fails until you remove the status, or set
  `status = "done"` on a leaf that inherits it. `dependencies` name sections
  in the same form as test references, path first. Keys starting with `x-`
  are free for your own use.
  Comments are not allowed in metadata blocks.
- `platforms` names the platforms, or groups of them, that `specrail.toml`
  declares and that a section's requirements must be verified on. Everything
  below inherits them, a section below can only narrow them, and
  `excluded_<platform>`, with the reason as its value, takes one out:

  ```toml
  platforms        = ["clients"]
  excluded_android = "Android has no menu bar"
  status_windows   = "planned"
  due_windows      = 2027-03-01
  ```

  `status`, `due`, `assigned` and `assigned-until`, followed by `_` and a
  platform's name, hold that platform's own status, due date and claim. Each
  platform of a section is a cell whose status is the less finished of the
  section's status and the platform's, so a section built on some platforms
  sets `status = "done"` and plans each platform still behind, never the
  other way around. `rg 'status_windows'` finds the work left on Windows.
