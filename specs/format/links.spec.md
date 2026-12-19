A spec names other sections and other spec files as it explains itself, and
it used to name them in prose that specrail neither read nor rewrote. A
sentence such as `the key that § 6.1 reports` went on naming that number
after the section was renumbered, moved or removed, and check still passed.
So a spec names a section, or a spec file, only with a Markdown link, which
specrail finds by its syntax as surely as it finds a citation line, and
checks and rewrites the same way.

In `specs/auth/login.spec.md`, for example:

```markdown
A session starts once
[§ 1.1.2 Accept password login](#-112-accept-password-login) succeeds, and
lasts as long as
[specs/auth/sessions.spec.md § 2.1 Create session](sessions.spec.md#-21-create-session)
says. Logging out is in [specs/auth/sessions.spec.md](sessions.spec.md).
```

The text of a link is what specrail checks. A **section link** names a
section in reference form, with its number and its title, so a link that has
drifted from its heading is reported as a stale reference is, and the
diagnostic shows the heading to fix it with. A section of the link's own file
is named without the path, which the reader already knows, and a section of
another file with it, from the project root, as everywhere else. A **file
link** names a spec file by its path. A section link is a citation, and what
the other specs say of citations holds for it, unless this spec says
otherwise.

The target of a link, in parentheses, is for people reading the spec where
the project is hosted, such as GitHub or GitLab, where a click takes them to
the section. specrail derives it from the heading or the file that the text
names, and nobody writes one by hand: an author writes
`[§ 1.1.2 Accept password login]`, and `specrail fmt` adds the rest. A host
resolves a link's path from the directory of the file it is in, so a
target's path starts there, while the text keeps the path that `rg` and
every reference use. A target's fragment is the anchor that the host gives
the heading. Hosts make anchors in different ways, so a project names its
host's Markdown flavor, GitHub's unless it says otherwise, and specrail
computes each anchor the way that host does, from the heading as the host
renders it, so that the click lands for every title, in every script.

A section number or a spec file's path anywhere else in a spec's prose is
reported, so that no name that check cannot follow is left behind. An example
that names nothing goes in a code span, as `§ 2.3.1` does. A citation line,
`specrail: see` and a section on a line of its own, still works in a spec
file, as it does everywhere else.

---

# § 1 Syntax

specrail reads links with a line scanner, as it reads the rest of a spec
file, so a link it checks sits on one line. A link spread over two lines is
still a link to GitHub, but its section number or path is then outside a
link, and [§ 2 Names outside links](#-2-names-outside-links) reports it.

## § 1.1 Link text

In a spec file's context and in the own prose of its sections, outside code
spans, fenced code blocks, heading lines and citation lines, a link's text
MUST start after a `[` that neither a `!` nor an escaping backslash
precedes, and end before the first `]` on the same line that no backslash
escapes and that closes no `[` opened within the text. A link is on one line,
but a code span can run over the end of a line of its paragraph, as the
project's Markdown flavor ([§ 5 Anchors](#-5-anchors)) reads the file, and
hides the links on each line it is on.

## § 1.2 Escapes

In a link's text, a backslash before an ASCII punctuation character MUST
stand for that character, as in CommonMark.

## § 1.3 Link target

A link's target MUST be the text between a `(` directly after the `]` that
ends its text and the `)` on the same line that closes it, counting the
parentheses opened within the target, but not those that a backslash
escapes. A link without such a `(`, or whose `(` nothing closes on its line,
MUST have no target.

## § 1.4 Section links

A link MUST be a section link when its text, without whitespace at its ends,
is a section in reference form, title included, or `§`, a space, a number
and a title, which names a section of the link's own file, with `%`
accepted in place of `§` in either.

## § 1.5 File links

A link MUST be a file link when its text, without whitespace at its ends, is
a path relative to the project root that ends in `.spec.md`.

## § 1.6 Malformed section links

check MUST report as an error a link that is not a section link but whose
text starts with `§` or `%`, blanks and a digit, or holds a blank followed by
them, saying that a section link gives the section's number and title.

## § 1.7 Other links into specs

check MUST report as an error a link that is neither a section link nor a
file link and whose target is a fragment alone, or a path that, read from
the directory of the link's file, names a spec file, with or without a
fragment, saying to write the section or the path as the link's text.

## § 1.8 External links

A link whose target starts with a URI scheme, such as `https:`, points
outside the project, whatever its text says, as a link to another
standard's numbered section does. A link MUST be neither a section link nor
a file link when its target is an absolute URI, a scheme and a colon, and
check MUST NOT report it as
[§ 1.6 Malformed section links](#-16-malformed-section-links) or
[§ 1.7 Other links into specs](#-17-other-links-into-specs) would.

# § 2 Names outside links

## § 2.1 Section numbers

check MUST report as an error each section sign followed by a space and a
digit in a spec file's context or own prose, outside code spans, fenced code
blocks, heading lines, citation lines, and the text and targets of links,
saying to name the section with a section link.

## § 2.2 Paths in code spans

check MUST report as an error each code span in a spec file's context or own
prose, outside fenced code blocks, heading lines and citation lines, whose
content, without whitespace at its ends, is the path of a spec file of the
project, saying to name the file with a file link.

## § 2.3 Bare paths

check MUST report as an error the path of a spec file of the project in a
spec file's context or own prose, outside code spans, fenced code blocks,
heading lines, citation lines, the text of section links and file links, and
the targets of links, where no character but whitespace, `(`, `"`, `'`, `“` or `‘` comes before
it, and none but whitespace, `.`, `,`, `;`, `:`, `!`, `?`, `)`, `"`, `'`,
`”` or `’` after it, saying to name the file with a file link.

# § 3 Matching

## § 3.1 Drifted section links

check MUST report a section link that is dangling or stale as an error, by
the rules that
[specs/format/references.spec.md § 3 Matching](references.spec.md#-3-matching)
gives for references, taking the link's own file for a link without a path,
with "link" in the message.

## § 3.2 Parents and unfinished sections

check MUST NOT report a section link for naming a parent section, or a
section whose effective status is not `done`.

## § 3.3 Never coverage

A section link MUST NOT count toward the coverage of the section it names.

## § 3.4 Own file

check MUST report as an error a section link whose text gives the path of
its own file, saying to run `specrail fmt`.

## § 3.5 Dangling file links

check MUST report as an error a file link whose path names no spec file,
and, when it would name one with `/` in place of each `\`, name that path in
the diagnostic.

# § 4 Targets

A target is written by specrail, from the heading or the file its link
names, so it changes when they do, and nobody has to keep it right by hand.
A link in a reason has none ([§ 9 Reasons](#-9-reasons)).

## § 4.1 Section link targets

The target of a section link MUST be `#` followed by the section's anchor
([§ 5 Anchors](#-5-anchors)), preceded, for a section of another spec
file, by that file's relative path
([§ 4.3 Relative paths](#-43-relative-paths)).

## § 4.2 File link targets

The target of a file link MUST be the spec file's relative path
([§ 4.3 Relative paths](#-43-relative-paths)).

## § 4.3 Relative paths

A spec file's relative path from a link MUST be `../` once for each
directory that holds the link's file but not the spec file, followed by the
part of the spec file's path below the deepest directory that holds both.

## § 4.4 Encoding

In a target, specrail MUST write each byte of a relative path or an anchor
that is below 0x21 or is 0x7F, or is one of `"`, `%`, `(`, `)`, `<`, `>`,
`[`, `\`, `]`, `^`, `` ` ``, `{`, `|` and `}`, or, in a path, `#` or `?`, as
`%` followed by its value in two uppercase hexadecimal digits, and every
other byte as it is.

## § 4.5 Checked targets

check MUST report as an error a section link or file link that names a
section or a spec file, and whose target is missing or differs from the one
that [§ 4.1 Section link targets](#-41-section-link-targets) or
[§ 4.2 File link targets](#-42-file-link-targets) gives, saying to run
`specrail fmt`, but not a section link to a section whose heading
[§ 5.4 Headings whose anchors cannot be known](#-54-headings-whose-anchors-cannot-be-known)
reports, whose anchor no target could give.

# § 5 Anchors

A Markdown host gives every heading an anchor made from the heading's text,
and each host makes it in its own way. GitHub drops the section sign and the
dots of `## § 6.1 The unjudged key` and turns each space into a hyphen,
which gives `-61-the-unjudged-key`. GitLab gives that heading the same
anchor, but not every heading: the two keep different characters, and
render some of the Markdown in a title differently. So a project names its
**Markdown flavor**, the way its host renders Markdown, and specrail makes
each anchor as that host does:

```toml
markdown_flavor = "gitlab"
```

Each flavor that specrail supports has a section under
[§ 8 Markdown flavors](#-8-markdown-flavors). A project that moves to
another host changes one line and runs fmt, which rewrites every target.
Nothing else notices, since neither a verdict key nor diff reads a target.

## § 5.1 Default flavor

`markdown_flavor` is an optional string in `specrail.toml` that names the
project's Markdown flavor. specrail MUST use the `github` flavor when it is
absent.

## § 5.2 Supported flavors

specrail MUST exit with status 2 when `markdown_flavor` is not a string, or
names a flavor that no section under
[§ 8 Markdown flavors](#-8-markdown-flavors) defines, and the error MUST
list the flavors it supports.

## § 5.3 Section anchors

A section's anchor MUST be the anchor that the project's Markdown flavor
gives the section's heading.

## § 5.4 Headings whose anchors cannot be known

Some headings get an anchor that depends on more than the heading, or on
how the host's HTML sanitizer reads it, or none at all, and a host is not
consistent about them. Raw HTML in a heading can hide the headings after it
from the host, or take their anchors away: an unclosed `<div>` does so on
GitHub, and an unclosed `<script>` on GitLab. GitHub numbers a footnote
reference by its place among the footnote references of the whole file. And
a heading without a word character gets an empty anchor, which GitHub gives
to a different heading than the one it belongs to. A section heading always
has a word character, its number, but it can be missing from the host's page
altogether: specrail finds section headings with a line scanner, which does
not read HTML, while a host shows the lines of an HTML block as they are.
check reports each of these, so that every heading of a spec that passes
gets the anchor its host gives it.

### § 5.4.1 Raw HTML in headings

check MUST report as an error a heading in a spec file whose inline content
holds raw HTML, saying to put it in a code span or to escape its `<` with a
backslash.

### § 5.4.2 Footnotes in headings

check MUST report as an error a heading in a spec file whose inline content
holds a footnote reference.

### § 5.4.3 Headings without a word

check MUST report as an error a heading in a spec file that holds neither
raw HTML nor a footnote reference, which make its slug unknown, and whose
slug, as the project's Markdown flavor makes it, is empty.

### § 5.4.4 Headings inside blocks

A line that starts with `<script>` or `<!--` opens an HTML block that only
its closing tag or `-->` ends, and one that starts with `<details>` a block
that only a blank line ends. Until then, a heading line is part of the block.

check MUST report as an error, at its heading, each section whose heading
line is inside an HTML block or a code block, as the project's Markdown
flavor reads the file, naming the line that the block starts on.

# § 6 Keeping links

fmt, mv, swap, rm and the language server keep section links pointing at the
same section, as they keep citation lines, and write each target as they go,
so that no command leaves behind a link that check reports.

## § 6.1 Writing targets

fmt MUST replace the target of each section link and file link in the spec
files it formats with the one that [§ 4 Targets](#-4-targets) gives, or
add it where the link has none, changing nothing else on the line.

## § 6.2 Own path

fmt MUST remove the path, and the blanks after it, from the text of each
section link that names a section of its own file.

## § 6.3 Section sign in links

fmt MUST replace each `%` used as a section sign in the text of a section
link with `§`.

## § 6.4 Backslashes in links

fmt MUST replace each `\` with `/` in the path of a section link or file link
that names no spec file but, with that replacement, names one of the spec
files it formats.

## § 6.5 Following sections

### § 6.5.1 fmt

When fmt renumbers a section, it MUST rewrite each section link in the
project that named the section so that it names its new heading, changing
only the link.

### § 6.5.2 mv

When mv renumbers, retitles or moves a section, it MUST rewrite each section
link in the project that named the section so that it names its new
heading, changing only the link.

### § 6.5.3 swap

When swap exchanges two sections, it MUST rewrite each section link in the
project that named a section whose heading changed so that it names its new
heading, changing only the link.

### § 6.5.4 rm

When rm renumbers a section, it MUST rewrite each section link in the
project that named the section so that it names its new heading, changing
only the link.

### § 6.5.5 Language server

The workspace edits that the language server returns for a rename, for the
renumber action and for a file rename MUST rewrite section links and file
links as `specrail mv` and `specrail fmt` would.

## § 6.6 Paths across files

When mv moves a section to another spec file, it MUST give each section link
that names a section of the moved subtree, or that lies in it, the path of
the spec file it names exactly when that file is not the link's own.

## § 6.7 File links follow files

mv MUST rewrite the path of each file link that names a spec file it moves.

## § 6.8 Targets kept

When the target of a section link or file link is the one that
[§ 4 Targets](#-4-targets) gives before fmt, mv, swap or rm changes the
project, it MUST be the one that [§ 4 Targets](#-4-targets) gives after.

## § 6.9 Section links block rm

rm MUST change nothing and exit with status 1 when a section link outside
what it would remove names a section it would remove, and MUST print each
such link to stderr as a diagnostic line.

## § 6.10 File links block rm

rm MUST change nothing and exit with status 1 when a file link outside what
it would remove names a spec file it would remove, and MUST print each such
link to stderr as a diagnostic line.

## § 6.11 Swaps across files

When swap exchanges sections of two spec files, it MUST give each section
link that names a section of either subtree, or that lies in one, the path
of the spec file it names exactly when that file is not the link's own.

# § 7 Reading links

A link's target is for a browser. Everywhere specrail shows a spec's prose
to an agent, a model or a person reviewing a change, the text of the link
is what counts, and the target only costs tokens and noise.

## § 7.1 Keywords in links

specrail MUST NOT recognize a requirement keyword in the text of a section
link, since a title there quotes another section.

## § 7.2 Context

`specrail context` MUST print each section link and file link without its
target, as `[`, its text and `]`.

## § 7.3 Judge sentences

A requirement's sentence
([specs/cli/judge.spec.md § 2.3 Sentences](../cli/judge.spec.md#-23-sentences))
MUST NOT end inside a link.

## § 7.4 Judge quotes

judge MUST quote each section link and file link in a requirement's sentence
and clause without its target, as `[`, its text and `]`.

## § 7.5 Judge keys

A subject's key
([specs/cli/judge.spec.md § 4.4 Keys](../cli/judge.spec.md#-44-keys))
MUST take each piece of prose with each section link replaced by its title,
and each file link by nothing, so that it does not change when a section or
a spec file that the prose links to is renumbered or moved.

## § 7.6 diff

diff MUST compare sections' own prose, both to match sections and to report
them reworded, with each section link replaced by its title, and each file
link by nothing, as a key takes it.

## § 7.7 Go to definition on section links

Go to definition on a section link MUST return the heading of the section it
names.

## § 7.8 Go to definition on file links

Go to definition on a file link MUST return the start of the spec file it
names.

## § 7.9 Find references

Find references on a section heading MUST return every section link that
names the section or a section in its subtree.

## § 7.10 Hover

Hovering over a section link MUST show the named section's heading, metadata
block and own prose.

## § 7.11 Completion

In the text of a link in a spec file, completion MUST offer spec file paths,
and after a section sign, the headings of the spec file whose path comes
before it, or, when none does, of the link's own file.

## § 7.12 Skill

The skill MUST tell the agent to name a section in a spec's prose with a
section link, and a spec file with a file link, and to leave out the target
for `specrail fmt` to add.

# § 8 Markdown flavors

A flavor is the way a host renders Markdown: which headings it finds in a
file, what text it reads from each, and how it turns that text into an
anchor. Each section here defines one: the name that `markdown_flavor`
gives it, the host it follows, and how it makes the anchor of a heading.
specrail supports exactly the flavors these sections define, and adds one
by adding a section. A target differs from one flavor to another only in
its anchor, since every host defined here resolves a link's path from the
directory of the file it is in, as [§ 4 Targets](#-4-targets) assumes.

The two flavors defined here make anchors alike in outline. Each renders a
heading into plain text, lowercases it, drops every character that is not
part of a word but the space and the hyphen, turns each space into a
hyphen, and adds a number to an anchor that an earlier heading has. They
differ in the details, which change the anchor of some titles, so each
section gives all of its own rules. The rules were checked by rendering the
same headings on each host and comparing the anchors it gave.

## § 8.1 GitHub

The `github` flavor is GitHub Flavored Markdown, as github.com renders the
Markdown files of a repository.

### § 8.1.1 Heading text

In the `github` flavor, a heading's text MUST be its inline content, without
the closing sequence of an ATX heading or whitespace at its ends, as GitHub
Flavored Markdown renders it into plain text: a code span gives its
content; emphasis, strong emphasis, strikethrough and a link give their
text; an autolink gives its address; an image, raw HTML and a footnote
reference give nothing; a line break gives nothing; a backslash escape
gives the character it escapes; a character reference gives the character
it stands for, or U+FFFD when it stands for none, and a numeric one is one
with up to eight digits, decimal or hexadecimal; and anything else gives
itself.

### § 8.1.2 Slugs

In the `github` flavor, a heading's slug MUST be its text lowercased by the
full lowercase mappings of the Unicode Character Database, leaving out the
mappings that depend on context or language, with every character removed
but the space (U+0020), `-` and those that are Alphabetic, a Mark, a
Decimal_Number, a Connector_Punctuation or a Join_Control, and each space
then replaced with `-`.

### § 8.1.3 Numbered anchors

In the `github` flavor, a heading's anchor MUST be its slug when no earlier
heading of its file has that anchor, and otherwise its slug followed by `-`
and the smallest positive integer that gives the anchor of no earlier
heading.

### § 8.1.4 Headings counted

The earlier headings of
[§ 8.1.3 Numbered anchors](#-813-numbered-anchors) MUST be those that
GitHub renders from the file: in its context and its sections, ATX and
setext, in block quotes and list items too, and none in a code block or an
HTML block.

### § 8.1.5 Unicode version

The `github` flavor MUST take the properties and mappings of
[§ 8.1.2 Slugs](#-812-slugs) from version 17.0 of the Unicode Character
Database.

## § 8.2 GitLab

The `gitlab` flavor is GitLab Flavored Markdown, as gitlab.com renders the
Markdown files of a repository. For most titles it gives the anchor that
GitHub gives. Where the two differ:

- GitLab lowercases a final Σ to ς, where GitHub lowercases every Σ to σ.
- GitLab keeps every number, such as ① and ², and drops the letters that
  are symbols, such as Ⓐ, and the joiners that shape some scripts. GitHub
  does the opposite.
- GitLab reads an image's alternative text, which GitHub leaves out.
- GitLab reads the line break of a heading spread over two lines as a
  space, which GitHub leaves out.
- GitLab reads a numeric character reference only up to seven decimal or
  six hexadecimal digits, as CommonMark has it, and GitHub up to eight of
  either.

### § 8.2.1 Heading text

In the `gitlab` flavor, a heading's text MUST be its inline content, without
the closing sequence of an ATX heading or whitespace at its ends, as GitLab
Flavored Markdown renders it into plain text: a code span gives its
content; emphasis, strong emphasis, strikethrough and a link give their
text; an autolink gives its address; an image gives its alternative text;
raw HTML and a footnote reference give nothing; a line break gives a space;
a backslash escape gives the character it escapes; a character reference
gives the character it stands for, or U+FFFD when it stands for none, and
a numeric one is one with up to seven decimal or six hexadecimal digits;
and anything else gives itself.

### § 8.2.2 Slugs

In the `gitlab` flavor, a heading's slug MUST be its text lowercased by the
full lowercase mappings of the Unicode Character Database, Final_Sigma's
among them, leaving out the mappings that depend on language, with every
character removed but the space (U+0020), `-` and those that are a Letter,
a Mark, a Number or a Connector_Punctuation, and each space then replaced
with `-`.

### § 8.2.3 Numbered anchors

In the `gitlab` flavor, a heading's anchor MUST be its slug when no earlier
heading of its file has that anchor, and otherwise its slug followed by `-`
and the smallest positive integer that gives the anchor of no earlier
heading.

### § 8.2.4 Headings counted

The earlier headings of
[§ 8.2.3 Numbered anchors](#-823-numbered-anchors) MUST be those that
GitLab renders from the file: in its context and its sections, ATX and
setext, in block quotes and list items too, and none in a code block or an
HTML block.

### § 8.2.5 Unicode version

The `gitlab` flavor MUST take the properties and mappings of
[§ 8.2.2 Slugs](#-822-slugs) from version 17.0 of the Unicode Character
Database.

# § 9 Reasons

A metadata block can take a section out of something, and gives a **reason**
when it does: the string that an `excluded_<platform>`, `unjudged` or
`unjudged_<platform>` key holds. A reason often leans on another section,
which covers what this one leaves out, and it is worth no more than that
section is. If the section goes, or comes to say something else, the
exclusion has to be thought through again, so a reason names a section as
prose does, with a link that specrail follows:

```toml
excluded_android = "Android has no menu bar; [§ 2.1 Toolbar] covers it"
unjudged_ios     = "[specs/ui/shots.spec.md § 1.2 Baselines] is compared by eye"
```

A host shows a metadata block as code, where nothing can be clicked, so a
link in a reason has no target: it is its text in brackets and no more.
Apart from targets, what this spec says of the links in prose holds for the
links in reasons too, and so does what it says of names outside links.

## § 9.1 Links in reasons

The links of a reason MUST be those that its text, once TOML's quotes and
escapes are read, would have as a line of a section's own prose, by the
rules of [§ 1 Syntax](#-1-syntax).

## § 9.2 Names outside links in reasons

check MUST report as an error each section number and each path of a spec
file in a reason that [§ 2 Names outside links](#-2-names-outside-links)
would have it report in a line of prose.

## § 9.3 Drifted links in reasons

check MUST report as an error a section link in a reason that is dangling
or stale, as [§ 3.1 Drifted section links](#-31-drifted-section-links) has
it, and a file link in a reason whose path names no spec file.

## § 9.4 Miswritten links in reasons

check MUST report as an error a link in a reason that
[§ 1.6 Malformed section links](#-16-malformed-section-links),
[§ 1.7 Other links into specs](#-17-other-links-into-specs) or
[§ 3.4 Own file](#-34-own-file) would have it report in prose.

## § 9.5 Targets in reasons

check MUST report as an error a section link or file link in a reason that
has a target, saying to run `specrail fmt`.

## § 9.6 Removing targets

fmt MUST remove the target, with its parentheses, of each section link and
file link in the reasons of the spec files it formats.

## § 9.7 Canonical links in reasons

fmt MUST write the text of each section link and file link in a reason as
[§ 6.2 Own path](#-62-own-path),
[§ 6.3 Section sign in links](#-63-section-sign-in-links) and
[§ 6.4 Backslashes in links](#-64-backslashes-in-links) have it write one
in prose.

## § 9.8 Reasons follow sections

### § 9.8.1 fmt

When fmt renumbers a section, it MUST rewrite each section link in a reason
that named the section so that it names its new heading.

### § 9.8.2 mv

When mv renumbers, retitles or moves a section, it MUST rewrite each section
link in a reason that named the section so that it names its new heading.

### § 9.8.3 swap

When swap exchanges two sections, it MUST rewrite each section link in a
reason that named a section whose heading changed so that it names its new
heading.

### § 9.8.4 rm

When rm renumbers a section, it MUST rewrite each section link in a reason
that named the section so that it names its new heading.

### § 9.8.5 Language server

The workspace edits that the language server returns for a rename, for the
renumber action and for a file rename MUST rewrite the links in reasons as
`specrail mv` and `specrail fmt` would.

### § 9.8.6 Moved spec files

mv MUST rewrite the path of each file link in a reason that names a spec
file it moves.

## § 9.9 Reasons across files

When mv or swap takes a section to another spec file, it MUST give each
section link in the section's reasons, those it writes onto the section
among them, the path of the spec file the link names exactly when that file
is not the section's new one.

## § 9.10 Reasons block rm

rm MUST change nothing and exit with status 1 when a link in a reason
outside what it would remove names a section or a spec file it would
remove, and MUST print each such link to stderr as a diagnostic line.

## § 9.11 Navigating from reasons

Go to definition and hover on a link in a reason MUST answer as they do on
the same link in prose.

## § 9.12 Finding reasons

Find references on a section heading MUST return every section link in a
reason that names the section or a section in its subtree.

## § 9.13 Completion in reasons

In the text of a link in a reason, completion MUST offer what it offers in
the text of a link in prose, escaped for the TOML string that holds it.

## § 9.14 Skill

The skill MUST tell the agent to name a section or a spec file in a reason
with a link, and to give it no target.
