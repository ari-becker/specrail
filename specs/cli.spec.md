# The command line

specrail is a single binary with no runtime dependencies other than `git`.

| Command | Purpose |
| --- | --- |
| `specrail init` | Create `specrail.toml` |
| `specrail check` | Verify specs, references and coverage |
| `specrail judge` | Ask a model whether the tests of each requirement still check what it says |
| `specrail context` | Print what an agent needs to read before working on a section |
| `specrail fmt` | Normalize spec files, renumber sections, rewrite references |
| `specrail mv` | Rename or move a section or spec file, rewriting references |
| `specrail swap` | Exchange two sections, rewriting references |
| `specrail rm` | Remove a section, spec file or directory once nothing names it |
| `specrail diff` | Show how the specs changed since a revision, section by section |
| `specrail claim` | Take a section for a limited time by pushing a claim commit |
| `specrail release` | Give up a claim early |
| `specrail hook` | Git hooks that let only claim commits be pushed to the claim branch |
| `specrail lsp` | Run the language server over stdin and stdout |
| `specrail skill` | Print the agent skill |

Agents pay for every byte of output in tokens. Commands print nothing beyond
what they were asked for, and paths are always relative to the project root.

Sections are named on the command line in reference form, the same text that
follows `specrail: ` on a reference or a citation, so an agent can paste one
straight from code into a command, word and all. Where `§` is hard to type,
`%` works in its place: `specrail context specs/auth/login.spec.md % 1.1.1`.

## Diagnostic lines

Commands that report problems in specs, in references or in `specrail.toml`
describe each problem in one line of the same shape, a diagnostic line:

```
<path>:<line>:<column>: <severity>: <message> [<code>]
```

`<path>` is relative to the project root, `<line>` and `<column>` count from
1, and `<severity>` is `error`, `warning` or `note`. An error or a warning
ends with its code, the name of its kind of problem
([§ 3.2 Diagnostic codes](#-32-diagnostic-codes)), and a note has none.
Terminals and editors turn this shape into a link. Each command's spec says where its diagnostics go: to
stdout when they are the command's output, as for `check`, or to stderr when
stdout carries something else, as for `rm`.

## Exit status

Commands share three exit statuses:

- 0: the command did what it was asked.
- 1: the command ran but found a problem, in the specs, in references, or with
  the section or claim it was asked about.
- 2: the command could not run, because of a usage error, a configuration
  error, or a failure to run `git` or to read or write files.

`specrail lsp` is the exception: the Language Server Protocol defines its exit
status.

The requirements below cover what every command shares: argument parsing and
the way diagnostic lines are written. Everything else a command prints is
specified with that command.

---

# § 1 Arguments

## § 1.1 Help

`specrail --help` MUST print to stdout a usage summary listing every command,
and `specrail <command> --help` MUST print that command's usage to stdout.
Both MUST exit with status 0. Given no command, and no option but `--color`,
specrail MUST do what `specrail --help` does.

## § 1.2 Usage errors

Given an unknown command, an unknown option, or a missing or malformed
argument, specrail MUST print the problem to stderr with a hint to run
`specrail <command> --help`, or `specrail --help` when the command itself is
missing or unknown, and exit with status 2. A missing command is not an error
by itself ([§ 1.1 Help](#-11-help)).

## § 1.3 Version

`specrail --version` MUST print to stdout the version that `build.zig.zon`
names, alone on a line, and exit with status 0.

## § 1.4 Sections pasted from a line

Wherever a command takes a section in reference form, it MUST accept and
ignore a leading `verifies` or `see` and the whitespace after it.

## § 1.5 Paths on Windows

On Windows, a command MUST accept `\` as well as `/` as the separator in every
path it is given, whether relative to the working directory or to the project
root, on its own or in reference form, and MUST print and write each such path
with `/`.

# § 2 Color

Color helps a person scan diagnostics in a terminal. Anywhere else, escape
codes cost agents tokens and stop editors from recognizing the
`<path>:<line>:<column>` shape, so by default color is only for terminals.
`--color=always` forces it on where it is wanted anyway, such as CI logs that
render it.

## § 2.1 Colored diagnostics

When color is on, specrail MUST color diagnostic lines: the location in bold,
and the severity in red for `error`, yellow for `warning` and cyan for
`note`.

## § 2.2 Color option

Every command MUST accept `--color=<when>`, where `<when>` is `auto`,
`always` or `never`.

## § 2.3 Automatic color

By default, and given `--color=auto`, color MUST be on exactly when the
output stream is a terminal and the `NO_COLOR` environment variable is unset
or empty, as described at https://no-color.org. Standard output and standard
error are a stream each, and only one of them may be a terminal, as when a
shell sends the other to a file.

## § 2.4 Forced color

Given `--color=always`, color MUST be on even when the output is not a
terminal or `NO_COLOR` is set, because an explicit option overrides the
environment, as no-color.org recommends.

## § 2.5 No color

Given `--color=never`, color MUST be off.

# § 3 Diagnostic text

## § 3.1 Control characters

In a diagnostic line, a command MUST write each control character of the
path and the message, but tab, escaped: `\n` for a line feed, `\r` for a
carriage return, and `\x` and two lowercase hexadecimal digits for the rest
of U+0000 to U+001F and for U+007F. File names, titles and metadata values
can hold any of them: written as they are, a line feed would split a
diagnostic over two lines, and an escape sequence would reach the terminal.

## § 3.2 Diagnostic codes

Each kind of error and warning has a code, a name that stays the same from
one release to the next. specrail's reference docs explain each code at
length: what makes specrail report it, why, and how to settle it, with an
example. A person or an agent who meets a diagnostic looks its code up
there, and a project lists codes in `warnings_as_errors`
([specs/config.spec.md § 2.11 Warnings as errors](config.spec.md#-211-warnings-as-errors))
to make the warnings it cares about errors.

A code names a problem, wherever specrail finds it and whichever command
reports it. A stale link is one problem in prose and in a reason, and a
malformed heading is one problem to check, and to fmt, mv, swap, rm, claim
and release, which refuse to rewrite a file that has errors and report them.
A problem that is an error in some cases and a warning in others, as a leaf
without a requirement is, keeps one code. Notes have no code: they report
work to do, not problems. Nor does an error that stops a command before it
reports on anything, such as a usage error or a file that cannot be read,
since it is not a diagnostic line.

### § 3.2.1 Codes

Each error and warning that a command writes as a diagnostic line MUST carry
the code that the tables of this section give its kind, and a warning MUST
keep its code when it is reported as an error.

### § 3.2.2 Codes in diagnostic lines

A command MUST end the message of each diagnostic line that has a code with a
space and the code in square brackets, as in
`this test verifies 3 sections, more than the 1 that max_verifies_per_test allows: ... [broad-test]`.

### § 3.2.3 Codes in JSON

Given `--json`, a command MUST give each diagnostic that has a code a `code`
field holding it, and MUST leave the code out of its `message`.

### § 3.2.4 Coverage codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `uncovered-leaf` | error | A done leaf that no test references ([specs/cli/check.spec.md § 1.1 Uncovered leaves](cli/check.spec.md#-11-uncovered-leaves)) |
| `reference-to-unverified-leaf` | error | A reference to a leaf whose status is `unverified` ([specs/cli/check.spec.md § 1.3 References to unverified leaves](cli/check.spec.md#-13-references-to-unverified-leaves)) |
| `uncovered-cell` | error | A done cell that no test from its platform references ([specs/cli/check.spec.md § 1.4 Uncovered cells](cli/check.spec.md#-14-uncovered-cells)) |
| `reference-outside-scope` | error | A reference from a file that belongs only to platforms outside the leaf's scope ([specs/cli/check.spec.md § 1.5 Cells a reference covers](cli/check.spec.md#-15-cells-a-reference-covers)) |
| `reference-in-no-platform` | warning | A reference to a leaf with a scope, from a file that belongs to no platform ([specs/cli/check.spec.md § 1.5 Cells a reference covers](cli/check.spec.md#-15-cells-a-reference-covers)) |
| `reference-to-unverified-cell` | error | A reference that covers cells whose status is `unverified` ([specs/cli/check.spec.md § 1.6 Unverified cells](cli/check.spec.md#-16-unverified-cells)) |
| `broad-test` | warning | A test that verifies more sections than `max_verifies_per_test` allows ([specs/cli/check.spec.md § 1.7 Broad tests](cli/check.spec.md#-17-broad-tests)) |

### § 3.2.5 Spec file codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `content-before-first-section` | error | Text below the separator, before the first section heading ([specs/format/spec-files.spec.md § 2.3 Content before the first section](format/spec-files.spec.md#-23-content-before-the-first-section)) |
| `empty-context` | error | A separator with no context above it ([specs/format/spec-files.spec.md § 2.4 Empty context](format/spec-files.spec.md#-24-empty-context)) |
| `section-heading-in-context` | error | A section heading above the separator ([specs/format/spec-files.spec.md § 2.6 Section headings in context](format/spec-files.spec.md#-26-section-headings-in-context)) |
| `setext-heading` | error | A heading made by underlining a line ([specs/format/spec-files.spec.md § 3.3 Setext headings](format/spec-files.spec.md#-33-setext-headings)) |
| `malformed-section-heading` | error | A heading below the separator that is not a section heading ([specs/format/spec-files.spec.md § 3.4 Section heading syntax](format/spec-files.spec.md#-34-section-heading-syntax)) |
| `heading-level-mismatch` | error | A heading whose level is not the number of parts of its section number ([specs/format/spec-files.spec.md § 3.5 Heading level equals depth](format/spec-files.spec.md#-35-heading-level-equals-depth)) |
| `first-heading-not-level-1` | error | A first section heading below level 1 ([specs/format/spec-files.spec.md § 3.6 Section tree](format/spec-files.spec.md#-36-section-tree)) |
| `heading-level-jump` | error | A heading more than one level deeper than the heading before it ([specs/format/spec-files.spec.md § 3.6 Section tree](format/spec-files.spec.md#-36-section-tree)) |
| `unclosed-code-block` | error | A fenced code block that runs to the end of the file ([specs/format/spec-files.spec.md § 3.8 Unclosed code blocks](format/spec-files.spec.md#-38-unclosed-code-blocks)) |
| `section-out-of-order` | error | A section whose number is not the one its place gives it ([specs/format/spec-files.spec.md § 4.1 Contiguous numbering](format/spec-files.spec.md#-41-contiguous-numbering)) |
| `duplicate-section` | error | Two sections of one file with the same number and title ([specs/format/spec-files.spec.md § 4.2 Duplicate headings](format/spec-files.spec.md#-42-duplicate-headings)) |
| `requirement-outside-leaf` | error | A requirement keyword in a file's context or in a parent section's own prose ([specs/format/spec-files.spec.md § 5.1 Requirements only in leaves](format/spec-files.spec.md#-51-requirements-only-in-leaves)) |
| `leaf-without-requirement` | error or warning | A leaf whose own prose states no requirement: an error once the leaf is built, and a warning until then ([specs/format/spec-files.spec.md § 5.3 Leaves state requirements](format/spec-files.spec.md#-53-leaves-state-requirements), [specs/format/spec-files.spec.md § 5.4 Unfinished leaves without requirements](format/spec-files.spec.md#-54-unfinished-leaves-without-requirements)) |

### § 3.2.6 Metadata codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `invalid-toml` | error | A statement of a metadata block, or of `specrail.toml`, that is not TOML at all ([specs/format/metadata.spec.md § 2.6 Text that is not TOML](format/metadata.spec.md#-26-text-that-is-not-toml)) |
| `unsupported-table` | error | A table, which a metadata block never holds, and `specrail.toml` only as an array of tables ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax), [specs/format/metadata.spec.md § 2.4 Arrays of tables in specrail.toml](format/metadata.spec.md#-24-arrays-of-tables-in-specrailtoml)) |
| `unsupported-inline-table` | error | An inline table ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax)) |
| `unsupported-dotted-key` | error | A dotted key ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax)) |
| `unsupported-quoted-key` | error | A quoted key ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax)) |
| `unsupported-multi-line-string` | error | A multi-line string ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax)) |
| `unsupported-float` | error | A float ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax)) |
| `unsupported-local-time` | error | A local time, without a date ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax)) |
| `date-time-without-offset` | error | A date-time without an offset ([specs/format/metadata.spec.md § 2.2 Unsupported syntax](format/metadata.spec.md#-22-unsupported-syntax)) |
| `duplicate-key` | error | A key given twice in one metadata block, or in `specrail.toml` ([specs/format/metadata.spec.md § 2.3 Duplicate keys](format/metadata.spec.md#-23-duplicate-keys)) |
| `comment-in-metadata` | error | A comment in a metadata block ([specs/format/metadata.spec.md § 2.5 No comments in metadata blocks](format/metadata.spec.md#-25-no-comments-in-metadata-blocks)) |
| `wrong-metadata-type` | error | A metadata key whose value, or an item of whose array, has the wrong type ([specs/format/metadata.spec.md § 3.1 Known keys](format/metadata.spec.md#-31-known-keys), [specs/format/metadata.spec.md § 3.3 Per-platform keys](format/metadata.spec.md#-33-per-platform-keys), [specs/cli/judge.spec.md § 6.1 The unjudged key](cli/judge.spec.md#-61-the-unjudged-key)) |
| `empty-exclusion-reason` | error | An `excluded_<platform>` that gives no reason ([specs/format/metadata.spec.md § 3.3 Per-platform keys](format/metadata.spec.md#-33-per-platform-keys)) |
| `empty-unjudged-reason` | error | An `unjudged` or `unjudged_<platform>` that gives no reason ([specs/cli/judge.spec.md § 6.1 The unjudged key](cli/judge.spec.md#-61-the-unjudged-key)) |
| `unknown-metadata-key` | error | A metadata key that no spec defines, and that does not start with `x-` ([specs/format/metadata.spec.md § 3.4 Keys with an underscore](format/metadata.spec.md#-34-keys-with-an-underscore), [specs/format/metadata.spec.md § 3.5 Unknown keys](format/metadata.spec.md#-35-unknown-keys)) |
| `unknown-status` | error | A `status` or `status_<platform>` that is not one of the four statuses ([specs/format/metadata.spec.md § 4.1 Status values](format/metadata.spec.md#-41-status-values)) |
| `expiry-without-assignee` | error | An `assigned-until` without an `assigned` beside it, for the section or for the platform ([specs/format/metadata.spec.md § 5.1 Expiry needs an assignee](format/metadata.spec.md#-51-expiry-needs-an-assignee), [specs/format/metadata.spec.md § 5.2 Per-platform expiry needs an assignee](format/metadata.spec.md#-52-per-platform-expiry-needs-an-assignee)) |
| `malformed-dependency` | error | A dependency entry that is not in reference form ([specs/format/metadata.spec.md § 6.1 Entry syntax](format/metadata.spec.md#-61-entry-syntax)) |
| `dangling-dependency` | error | A dependency entry that names no section ([specs/format/metadata.spec.md § 6.2 Targets](format/metadata.spec.md#-62-targets)) |
| `stale-dependency` | error | A dependency entry whose number or title no longer matches the section it names ([specs/format/metadata.spec.md § 6.2 Targets](format/metadata.spec.md#-62-targets)) |
| `built-depends-on-unbuilt` | error | A built section that depends on a section that is not built ([specs/format/metadata.spec.md § 6.3 Built work does not wait on unbuilt work](format/metadata.spec.md#-63-built-work-does-not-wait-on-unbuilt-work)) |
| `cell-depends-on-unbuilt-cell` | error | A built cell that depends on a cell of the same platform that is not built ([specs/format/metadata.spec.md § 6.4 Dependencies between scopes](format/metadata.spec.md#-64-dependencies-between-scopes)) |

### § 3.2.7 Platform codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `undeclared-platform` | error | A platform or group that `specrail.toml` does not declare, named in `platforms` or in a per-platform key ([specs/format/platforms.spec.md § 1.1 Naming platforms](format/platforms.spec.md#-11-naming-platforms), [specs/format/platforms.spec.md § 1.5 Per-platform keys in scope](format/platforms.spec.md#-15-per-platform-keys-in-scope)) |
| `platform-outside-parent-scope` | error | A platform or group in `platforms` that is outside the scope of the section above ([specs/format/platforms.spec.md § 1.2 Narrowing](format/platforms.spec.md#-12-narrowing)) |
| `exclusion-outside-scope` | error | An `excluded_<platform>` for a platform outside the section's scope ([specs/format/platforms.spec.md § 1.3 Exclusions](format/platforms.spec.md#-13-exclusions)) |
| `platform-key-without-scope` | error | A per-platform key on a section that has no scope ([specs/format/platforms.spec.md § 1.6 Keys without a scope](format/platforms.spec.md#-16-keys-without-a-scope)) |
| `empty-scope` | error | A section whose `platforms` or exclusions leave no platform in its scope ([specs/format/platforms.spec.md § 1.4 Empty scope](format/platforms.spec.md#-14-empty-scope)) |
| `group-in-platform-key` | error | A per-platform key that names a group ([specs/format/platforms.spec.md § 1.5 Per-platform keys in scope](format/platforms.spec.md#-15-per-platform-keys-in-scope)) |
| `platform-key-outside-scope` | error | A per-platform key for a platform outside the section's scope ([specs/format/platforms.spec.md § 1.5 Per-platform keys in scope](format/platforms.spec.md#-15-per-platform-keys-in-scope)) |
| `platform-status-changes-nothing` | warning | A `status_<platform>` more finished than its section's status ([specs/format/platforms.spec.md § 2.3 Platform statuses that change nothing](format/platforms.spec.md#-23-platform-statuses-that-change-nothing)) |

### § 3.2.8 Reference and citation codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `malformed-reference` | error | A line with `specrail:` that is not a reference or a citation ([specs/format/references.spec.md § 1.5 Malformed references](format/references.spec.md#-15-malformed-references)) |
| `dangling-reference` | error | A reference that names no section ([specs/format/references.spec.md § 3.1 Dangling references](format/references.spec.md#-31-dangling-references), [specs/format/references.spec.md § 3.4 Backslashes in paths](format/references.spec.md#-34-backslashes-in-paths)) |
| `stale-reference` | error | A reference whose number or title no longer matches the section it names ([specs/format/references.spec.md § 3.2 Stale references](format/references.spec.md#-32-stale-references)) |
| `reference-to-parent-section` | error | A reference to a section that has sections below it ([specs/format/references.spec.md § 3.3 References name leaves](format/references.spec.md#-33-references-name-leaves)) |
| `malformed-citation` | error | A citation that is not in reference form ([specs/format/references.spec.md § 4.2 Citation targets](format/references.spec.md#-42-citation-targets)) |
| `dangling-citation` | error | A citation that names no section ([specs/format/references.spec.md § 4.2 Citation targets](format/references.spec.md#-42-citation-targets)) |
| `stale-citation` | error | A citation whose number or title no longer matches the section it names ([specs/format/references.spec.md § 4.2 Citation targets](format/references.spec.md#-42-citation-targets)) |

### § 3.2.9 Link codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `malformed-section-link` | error | A link whose text starts as a section's does, but is not a section in reference form ([specs/format/links.spec.md § 1.6 Malformed section links](format/links.spec.md#-16-malformed-section-links), [specs/format/links.spec.md § 9.4 Miswritten links in reasons](format/links.spec.md#-94-miswritten-links-in-reasons)) |
| `unnamed-link-into-spec` | error | A link into a spec file whose text names neither a section nor the file ([specs/format/links.spec.md § 1.7 Other links into specs](format/links.spec.md#-17-other-links-into-specs), [specs/format/links.spec.md § 9.4 Miswritten links in reasons](format/links.spec.md#-94-miswritten-links-in-reasons)) |
| `section-number-outside-link` | error | A section number outside a link ([specs/format/links.spec.md § 2.1 Section numbers](format/links.spec.md#-21-section-numbers), [specs/format/links.spec.md § 9.2 Names outside links in reasons](format/links.spec.md#-92-names-outside-links-in-reasons)) |
| `spec-path-in-code-span` | error | A spec file's path in a code span ([specs/format/links.spec.md § 2.2 Paths in code spans](format/links.spec.md#-22-paths-in-code-spans), [specs/format/links.spec.md § 9.2 Names outside links in reasons](format/links.spec.md#-92-names-outside-links-in-reasons)) |
| `spec-path-outside-link` | error | A spec file's path outside a link ([specs/format/links.spec.md § 2.3 Bare paths](format/links.spec.md#-23-bare-paths), [specs/format/links.spec.md § 9.2 Names outside links in reasons](format/links.spec.md#-92-names-outside-links-in-reasons)) |
| `dangling-section-link` | error | A section link that names no section ([specs/format/links.spec.md § 3.1 Drifted section links](format/links.spec.md#-31-drifted-section-links), [specs/format/links.spec.md § 9.3 Drifted links in reasons](format/links.spec.md#-93-drifted-links-in-reasons)) |
| `stale-section-link` | error | A section link whose number or title no longer matches the section it names ([specs/format/links.spec.md § 3.1 Drifted section links](format/links.spec.md#-31-drifted-section-links), [specs/format/links.spec.md § 9.3 Drifted links in reasons](format/links.spec.md#-93-drifted-links-in-reasons)) |
| `own-path-in-section-link` | error | A section link that gives the path of its own file ([specs/format/links.spec.md § 3.4 Own file](format/links.spec.md#-34-own-file), [specs/format/links.spec.md § 9.4 Miswritten links in reasons](format/links.spec.md#-94-miswritten-links-in-reasons)) |
| `dangling-file-link` | error | A file link that names no spec file ([specs/format/links.spec.md § 3.5 Dangling file links](format/links.spec.md#-35-dangling-file-links), [specs/format/links.spec.md § 9.3 Drifted links in reasons](format/links.spec.md#-93-drifted-links-in-reasons)) |
| `missing-link-target` | error | A section or file link in prose without a target ([specs/format/links.spec.md § 4.5 Checked targets](format/links.spec.md#-45-checked-targets)) |
| `wrong-link-target` | error | A section or file link in prose whose target is not the one specrail writes ([specs/format/links.spec.md § 4.5 Checked targets](format/links.spec.md#-45-checked-targets)) |
| `link-target-in-reason` | error | A link in a reason that has a target ([specs/format/links.spec.md § 9.5 Targets in reasons](format/links.spec.md#-95-targets-in-reasons)) |
| `raw-html-in-heading` | error | A heading that holds raw HTML ([specs/format/links.spec.md § 5.4.1 Raw HTML in headings](format/links.spec.md#-541-raw-html-in-headings)) |
| `footnote-in-heading` | error | A heading that holds a footnote reference ([specs/format/links.spec.md § 5.4.2 Footnotes in headings](format/links.spec.md#-542-footnotes-in-headings)) |
| `heading-without-word` | error | A heading with no letter or digit ([specs/format/links.spec.md § 5.4.3 Headings without a word](format/links.spec.md#-543-headings-without-a-word)) |
| `heading-inside-html-block` | error | A section heading inside an HTML block ([specs/format/links.spec.md § 5.4.4 Headings inside blocks](format/links.spec.md#-544-headings-inside-blocks)) |
| `heading-inside-code-block` | error | A section heading inside a fenced code block ([specs/format/links.spec.md § 5.4.4 Headings inside blocks](format/links.spec.md#-544-headings-inside-blocks)) |

### § 3.2.10 Verdict codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `malformed-format-line` | error | A first line of `specrail.verdicts` that does not name its format ([specs/cli/judge.spec.md § 4.2 Format line](cli/judge.spec.md#-42-format-line), [specs/cli/judge.spec.md § 4.10 Malformed lines](cli/judge.spec.md#-410-malformed-lines)) |
| `malformed-verdict-line` | error | A line of `specrail.verdicts` that does not follow its syntax ([specs/cli/judge.spec.md § 4.3 Line syntax](cli/judge.spec.md#-43-line-syntax), [specs/cli/judge.spec.md § 4.10 Malformed lines](cli/judge.spec.md#-410-malformed-lines)) |
| `duplicate-verdict` | error | Two lines of `specrail.verdicts` with one key, provider and model ([specs/cli/judge.spec.md § 4.10 Malformed lines](cli/judge.spec.md#-410-malformed-lines)) |
| `confidence-count-mismatch` | error | A current line that gives a subject more or fewer confidences than it has requirements ([specs/cli/judge.spec.md § 4.10 Malformed lines](cli/judge.spec.md#-410-malformed-lines)) |
| `subject-not-judged` | error | A subject without a current line, whatever older lines it has ([specs/cli/judge.spec.md § 7.2 Subjects not judged](cli/judge.spec.md#-72-subjects-not-judged)) |
| `requirement-in-doubt` | error | A requirement whose confidence is below the minimum ([specs/cli/judge.spec.md § 7.3 Requirements in doubt](cli/judge.spec.md#-73-requirements-in-doubt)) |
| `kept-verdict` | warning | A requirement that the current model doubts, of a subject that passes on an older model's verdict ([specs/cli/judge.spec.md § 9.2 Kept verdicts](cli/judge.spec.md#-92-kept-verdicts)) |

### § 3.2.11 Command codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `unformatted-file` | error | A file that `specrail fmt` would change, which `specrail fmt --check` reports ([specs/cli/fmt.spec.md § 4.2 Check mode](cli/fmt.spec.md#-42-check-mode)) |
| `reference-to-removed-section` | error | A reference to a section that `specrail rm` would remove ([specs/cli/rm.spec.md § 3.1 Names outside](cli/rm.spec.md#-31-names-outside)) |
| `citation-of-removed-section` | error | A citation of a section that `specrail rm` would remove ([specs/cli/rm.spec.md § 3.1 Names outside](cli/rm.spec.md#-31-names-outside)) |
| `dependency-on-removed-section` | error | A dependency entry naming a section that `specrail rm` would remove ([specs/cli/rm.spec.md § 3.1 Names outside](cli/rm.spec.md#-31-names-outside)) |
| `link-to-removed-section` | error | A section link, in prose or in a reason, to a section that `specrail rm` would remove ([specs/format/links.spec.md § 6.9 Section links block rm](format/links.spec.md#-69-section-links-block-rm), [specs/format/links.spec.md § 9.10 Reasons block rm](format/links.spec.md#-910-reasons-block-rm)) |
| `link-to-removed-file` | error | A file link, in prose or in a reason, to a spec file that `specrail rm` would remove ([specs/format/links.spec.md § 6.10 File links block rm](format/links.spec.md#-610-file-links-block-rm), [specs/format/links.spec.md § 9.10 Reasons block rm](format/links.spec.md#-910-reasons-block-rm)) |
| `stale-reference-to-removed-section` | error | A reference that matches no section, but has the title of one that `specrail rm` would remove and its file's path ([specs/cli/rm.spec.md § 3.2 Stale names](cli/rm.spec.md#-32-stale-names)) |
| `stale-citation-of-removed-section` | error | A citation that matches no section, but has the title of one that `specrail rm` would remove and its file's path ([specs/cli/rm.spec.md § 3.2 Stale names](cli/rm.spec.md#-32-stale-names)) |
| `stale-dependency-on-removed-section` | error | A dependency entry that matches no section, but has the title of one that `specrail rm` would remove and its file's path ([specs/cli/rm.spec.md § 3.2 Stale names](cli/rm.spec.md#-32-stale-names)) |
| `stale-link-to-removed-section` | error | A section link, in prose or in a reason, that matches no section, but has the title of one that `specrail rm` would remove and its file's path ([specs/cli/rm.spec.md § 3.2 Stale names](cli/rm.spec.md#-32-stale-names)) |

### § 3.2.12 Configuration codes

specrail MUST report each problem below under the code beside it.

| Code | Reported as | Problem |
| --- | --- | --- |
| `wrong-config-type` | error | A key of `specrail.toml` whose value, or an item of whose array, has the wrong type ([specs/config.spec.md § 2 Keys](config.spec.md#-2-keys)) |
| `unknown-config-key` | error | A key of `specrail.toml` that no spec defines ([specs/config.spec.md § 2.10 Unknown keys](config.spec.md#-210-unknown-keys)) |
| `unknown-config-table` | error | An array of tables other than `[[platforms]]` ([specs/config.spec.md § 2.10 Unknown keys](config.spec.md#-210-unknown-keys)) |
| `missing-spec-root` | error | A `specrail.toml` without `spec_root` ([specs/config.spec.md § 2.1 Spec root](config.spec.md#-21-spec-root)) |
| `spec-root-outside-project` | error | A `spec_root` that is absolute, or leaves the project root ([specs/config.spec.md § 2.1 Spec root](config.spec.md#-21-spec-root)) |
| `spec-root-not-found` | error | A `spec_root` that names nothing ([specs/config.spec.md § 2.1 Spec root](config.spec.md#-21-spec-root)) |
| `spec-root-not-directory` | error | A `spec_root` that names a file ([specs/config.spec.md § 2.1 Spec root](config.spec.md#-21-spec-root)) |
| `spec-root-symbolic-link` | error | A `spec_root` that is a symbolic link, or lies below one ([specs/config.spec.md § 2.1 Spec root](config.spec.md#-21-spec-root)) |
| `invalid-claim-max-hours` | error | A `claim_max_hours` that is not a positive integer ([specs/config.spec.md § 2.7 Maximum claim duration](config.spec.md#-27-maximum-claim-duration)) |
| `invalid-max-verifies-per-test` | error | A `max_verifies_per_test` that is not a positive integer ([specs/config.spec.md § 2.8 Maximum references per test](config.spec.md#-28-maximum-references-per-test)) |
| `invalid-judge-min-confidence` | error | A `judge_min_confidence` that is not an integer from 1 to 100 ([specs/cli/judge.spec.md § 1.3 Minimum confidence](cli/judge.spec.md#-13-minimum-confidence)) |
| `invalid-judge-concurrency` | error | A `judge_concurrency` that is not an integer from 1 to 128 ([specs/cli/judge.spec.md § 1.7 Concurrency](cli/judge.spec.md#-17-concurrency)) |
| `unsupported-markdown-flavor` | error | A `markdown_flavor` that names no flavor specrail supports ([specs/format/links.spec.md § 5.2 Supported flavors](format/links.spec.md#-52-supported-flavors)) |
| `judge-provider-missing` | error | A key of the judge's without `judge_provider` ([specs/cli/judge.spec.md § 1.1.3 Provider and model](cli/judge.spec.md#-113-provider-and-model)) |
| `judge-model-missing` | error | A `judge_provider` without `judge_model` ([specs/cli/judge.spec.md § 1.1.3 Provider and model](cli/judge.spec.md#-113-provider-and-model)) |
| `unsupported-judge-provider` | error | A `judge_provider` that names no provider specrail supports ([specs/cli/judge.spec.md § 1.2 Supported providers and models](cli/judge.spec.md#-12-supported-providers-and-models)) |
| `unsupported-judge-model` | error | A `judge_model` that names no model specrail supports from the provider ([specs/cli/judge.spec.md § 1.2 Supported providers and models](cli/judge.spec.md#-12-supported-providers-and-models)) |
| `unknown-question-placeholder` | error | A placeholder in `judge_question` that specrail does not know ([specs/cli/judge.spec.md § 1.6.4 Invalid wording](cli/judge.spec.md#-164-invalid-wording)) |
| `question-without-sentence` | error | A `judge_question` without `{sentence}` ([specs/cli/judge.spec.md § 1.6.4 Invalid wording](cli/judge.spec.md#-164-invalid-wording)) |
| `unnamed-platform-entry` | error | A `[[platforms]]` entry without a `name` ([specs/config.spec.md § 2.9.1 Platforms and groups](config.spec.md#-291-platforms-and-groups)) |
| `platform-and-group` | error | A `[[platforms]]` entry with both `include` and `members` ([specs/config.spec.md § 2.9.1 Platforms and groups](config.spec.md#-291-platforms-and-groups)) |
| `neither-platform-nor-group` | error | A `[[platforms]]` entry with neither `include` nor `members` ([specs/config.spec.md § 2.9.1 Platforms and groups](config.spec.md#-291-platforms-and-groups)) |
| `exclude-without-include` | error | A `[[platforms]]` entry with `exclude` but no `include` ([specs/config.spec.md § 2.9.1 Platforms and groups](config.spec.md#-291-platforms-and-groups)) |
| `invalid-platform-name` | error | A platform's name with other characters than lowercase letters, digits and `-` ([specs/config.spec.md § 2.9.2 Platform names](config.spec.md#-292-platform-names)) |
| `duplicate-platform` | error | A name that two `[[platforms]]` entries share ([specs/config.spec.md § 2.9.2 Platform names](config.spec.md#-292-platform-names)) |
| `empty-group` | error | A group whose `members` is empty ([specs/config.spec.md § 2.9.3 Group members](config.spec.md#-293-group-members)) |
| `group-in-group` | error | A group with a member that is a group ([specs/config.spec.md § 2.9.3 Group members](config.spec.md#-293-group-members)) |
| `undeclared-group-member` | error | A group with a member that `specrail.toml` does not declare ([specs/config.spec.md § 2.9.3 Group members](config.spec.md#-293-group-members)) |
| `unknown-platform-entry-key` | error | A key of a `[[platforms]]` entry other than `name`, `include`, `exclude` and `members` ([specs/config.spec.md § 2.9.6 Entry keys](config.spec.md#-296-entry-keys)) |
| `unknown-warning-code` | error | A string in `warnings_as_errors` that is not the code of a warning ([specs/config.spec.md § 2.11 Warnings as errors](config.spec.md#-211-warnings-as-errors)) |

## § 3.3 Errors in specrail.toml

A command that `specrail.toml` keeps from running MUST print the error to
stderr as a diagnostic line, at the line and column of the key, value or
table header that the error is about, or at line 1, column 1, when that is a
key that is missing, so that it is escaped and colored as any other
diagnostic is.
