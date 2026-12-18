A reference is a single line in a test that claims a leaf section: the test
next to it verifies that section. A citation is a single line anywhere that
names a section without claiming it: in a production comment, in
documentation, or in a spec's prose. One word after the marker says which a
line is, `verifies` or `see`, and only references count toward coverage.

Both are written to be found with `rg`. One line carries the whole address,
so `rg 'login.spec.md § 1.1.2'` finds every line that names a section,
`rg 'specrail: verifies specs/auth/'` finds every test of a directory of
specs, and `rg 'specrail: see '` finds every citation. A test that verifies
several sections carries one line for each, all of them together above it, so
that specrail can tell which sections one test verifies.

```zig
// specrail: verifies specs/auth/login.spec.md § 1.1.2 Accept password login
// specrail: verifies specs/auth/sessions.spec.md § 2.1 Create session
test "password login creates a session" { ... }

// specrail: see specs/auth/login.spec.md § 1.1 Providers
fn startLogin(provider: Provider) void { ... }
```

---

# § 1 Syntax

## § 1.1 Reference line

A reference MUST be a line of the form
`<prefix>specrail: verifies <path> § <number> <title>`, where `<path>` is the
path of a spec file relative to the project root with `/` separators, and
`<number>` and `<title>` follow the section heading syntax in
[specs/format/spec-files.spec.md](spec-files.spec.md). The path ends at the
blanks before the first section sign that follows a blank, so that it may hold
blanks, as the names of files do.

## § 1.2 Line words

The first token after `specrail:` MUST be `verifies`, which makes the line a
reference, or `see`, which makes it a citation, written in lowercase and
followed by whitespace. The word says what the line claims, so every line
says it.

## § 1.3 Comment prefix

specrail MUST treat a line as a reference or a citation only when the text
before `specrail:` consists solely of whitespace and the characters
`/ * # - ; % ! < ( {`.
This admits the comment markers of most languages (`//`, `#`, `--`, `;`, `%`,
`/*`, `<!--`, `(*`, `{-`) and excludes string literals and Zig multiline
strings (`\\`), which is where test fixtures for reference syntax live.

## § 1.4 Block comment closers

When the text before `specrail:` holds the opener of a block comment, `/*`,
`<!--`, `(*` or `{-`, specrail MUST remove the closer that matches it, `*/`,
`-->`, `*)` or `-}`, from the end of the title of a reference or citation,
with any whitespace before it, before matching it. On any other line a
closer is part of the title, so that a title may end in one. Where specrail
writes a title that ends in its line's closer, as mv and completion do, and
nothing after the title ends in that closer, it MUST write the closer once
more after the title, so that the line names the title.

## § 1.5 Malformed references

check MUST report as an error a line that has a valid prefix and `specrail:`
but does not otherwise match the syntax of a reference or a citation, so
that a mistyped reference cannot silently fail to count. A line whose first
token after `specrail:` is neither `verifies` nor `see` is a malformed
reference, and the error MUST name both words.

# § 2 Scanning

References and citations are found by a plain line scan, the same way an
agent finds them with `rg`. No programming language is parsed.

## § 2.1 Scanned files

specrail MUST scan for references and citations every file found by the file
scan, except files under the spec root, files that the `include` and
`exclude` patterns in `specrail.toml` leave out, and binary files.

## § 2.2 Binary files

specrail MUST treat a file as binary when its first 8000 bytes contain a NUL
byte.

## § 2.3 Line endings

specrail MUST accept both `\n` and `\r\n` line endings, and MUST NOT include a
`\r` in a parsed title.

## § 2.4 Citations in spec files

specrail MUST recognize citations in spec files, in a file's context and in
the prose of its sections, on every line outside fenced code blocks and
heading lines, and MUST ignore every other line there that has the marker,
references included. In Markdown a citation is a line of its own: bare, a
list item, or an HTML comment. Inside a fenced code block nothing is
recognized, which keeps the examples in specs inert.

## § 2.5 Reference groups

specrail MUST treat references on consecutive lines of one scanned file as
one reference group, the references of one test, malformed references
included. Any other line, whether a citation, a blank line or code, MUST end
the group.

# § 3 Matching

A reference matches a section when its path names the section's spec file and
both its number and its title equal the section's. Anything less is reported,
so drift between specs and tests is never silent.

A number drifts when sections are added or removed beside the one it names,
so a section with the reference's title is taken for the one it meant only
under the parent its number points into: the section numbered, as written
or by its position, as its number is without its last component, or no
section, for a number of one component. A section deleted by hand can share
its title with a section under another parent, and a diagnostic that
offered that one would invite an agent to point the deleted section's test
at a requirement it was not written for, as fmt does not (see
[specs/cli/fmt.spec.md](../cli/fmt.spec.md)).

## § 3.1 Dangling references

check MUST report as an error a reference that is dangling: one whose path
names no spec file, or whose spec file has neither a section with its number
nor a section with its title under the parent its number points into.

## § 3.2 Stale references

check MUST report as an error a reference that is stale: one whose spec file
has a section with its number but a different title, or a section with its
title but a different number under the parent its number points into. The diagnostic MUST show the
current heading of each such section, and of no other, so an agent can fix
the reference without opening the spec.

## § 3.3 References name leaves

check MUST report a reference to a parent section as an error.

## § 3.4 Backslashes in paths

A path is a spec file's identity, so it has one spelling on every platform,
with `/`, as git writes it. When the path of a dangling reference names no
spec file but would name one with `/` in place of each `\`, check MUST say so
in the diagnostic and name that path, so that a path written the Windows way
is plain to fix.

# § 4 Citations

A citation points a reader at a section: a comment above the code that a
section governs, a page of documentation, or a spec that builds on another.
It claims nothing, so it never counts as coverage, but it is checked and
rewritten like a reference, so it cannot go stale silently. In code and
documentation, only a whole line is a citation. In a spec's prose, a section
is named in the middle of a sentence with a link, which is a citation too
(see [specs/format/links.spec.md](links.spec.md)).

## § 4.1 Citation line

A citation MUST be a line of the form
`<prefix>specrail: see <path> § <number> <title>`, and MUST follow the rules
of [§ 1 Syntax](#-1-syntax) for references in everything but its word.

## § 4.2 Citation targets

check MUST report a citation that is dangling, stale or malformed as an error,
by the rules of [§ 1 Syntax](#-1-syntax) and [§ 3 Matching](#-3-matching) for
references, with "citation" in the message. Unlike a reference, a citation MAY
name a parent section.

## § 4.3 Never coverage

A citation MUST NOT count toward the coverage of the section it names, and
check MUST NOT report a citation for naming a section that is not `done`.
