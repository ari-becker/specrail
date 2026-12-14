# specrail

specrail is a command-line tool, written in Zig, that keeps natural-language
specs linked to the tests that prove them. It is built for AI agents first:
everything it reads and prints is designed to be found with `rg` and to cost
few tokens. It optimizes for ease of searching and reading, not ease of
writing.

This file is the root of the spec tree. Everything in it is context for every
spec in this repository.

## How the pieces fit

- A **spec** is prose organized into numbered sections (`§ 2.3.1`). Leaf
  sections hold the requirements, written with RFC 2119 keywords.
- A **test** proves a leaf by carrying a one-line reference comment that names
  the spec file and the section's full heading. Anything else that mentions a
  section, such as production code, documentation or another spec, can carry
  a one-line citation instead, which is checked the same way but proves
  nothing. A word on each line says which it is, so
  `rg 'specrail: verifies specs/auth/'` finds the tests of a directory of
  specs, `rg 'specrail: see '` finds the citations, and
  `rg 'login.spec.md § 1.1.2'` finds every line that names a section.
- `specrail check` fails while any finished leaf has no test, or while any
  reference has drifted from the heading it names. It is the signal an agent
  hill-climbs against.
- `specrail context` gives an agent exactly the text it needs for one section:
  the section, its ancestor sections, and the context of every spec file above
  it in the tree.
- `specrail claim` is for fleets of autonomous agents. It lets an agent take a
  section for a limited time by pushing a tiny commit to `main`, so agents
  working in parallel do not build the same thing twice. An agent that a person
  drives from a terminal does not need it.
- `specrail fmt`, `specrail mv`, `specrail swap` and the language server keep
  references and citations correct as specs are renumbered, retitled, moved
  and reordered, and `specrail rm` removes a section only once nothing names
  it.

specrail never runs tests. It tracks that every requirement is claimed by at
least one test, and by one from each platform in its scope. A project can also
have a model judge whether the tests that claim each requirement still check
what it says (see [specs/cli/judge.spec.md](cli/judge.spec.md)), and check
then holds the project to the verdicts, without running anything either.

## How specs are organized

Specs form one tree, from this file down to single requirements. A spec file
is the parent of the directory with the same name beside it, and an agent
reads each level's context before the level below it.

```
specs/
  root.spec.md        context for every spec (this file)
  auth.spec.md        parent of auth/: auth-wide context and requirements
  auth/
    login.spec.md     context for login, then sections § 1, § 1.1, § 1.1.1 ...
    sessions.spec.md
```

A spec file becomes a parent by gaining a directory beside it. The file does
not move, so references to its sections do not change.

## What specrail leaves out

Specs say what the product does. They do not record plans, tasks, scenarios,
decision logs or lessons. An agent makes its own plan for implementing a
section; if that plan diverges from what was wanted, the spec was not clear
enough and gets more detail. The history of plans is not worth keeping in the
repository. Given/When/Then is allowed in prose, but nothing requires it.

The one piece of coordination state specs hold is a claim: who is working on
a section, and until when. It is two lines of metadata, and it expires on its
own.

Links run one way: tests point at specs, and specs never list their tests.
There are two kinds of link, and only one of them counts: a reference says
"this test verifies that section", and a citation says only "see that
section". A spec names a section, or another spec file, in its prose with a
Markdown link, which is a citation too, checked and kept up to date as a
citation line is (see [specs/format/links.spec.md](format/links.spec.md)).

## Glossary

- **project root**: the directory containing `specrail.toml`.
- **spec root**: the directory named by `spec_root` in `specrail.toml`. Every
  spec lives under it.
- **spec file**: a file under the spec root whose name ends in `.spec.md`.
- **separator**: a `---` line, after a blank line, between a spec file's
  context and its sections.
- **context**: the part of a spec file before its separator, or the whole file
  when it has no sections. Context explains; it never holds requirements.
- **parent file**: a spec file `<name>.spec.md` beside a directory `<name>/`.
  Its context applies to every spec under that directory. `root.spec.md` in
  the spec root is the parent file of the whole tree.
- **ancestor files**: the parent files above a spec file, from `root.spec.md`
  inward.
- **section**: a heading of the form `§ <number> <title>` and everything up to
  the next heading.
- **leaf**: a section with no child sections. **parent section**: a section
  with at least one child.
- **own prose**: a section's text after its heading and metadata block, up to
  the next heading.
- **context prose**: a spec file's context and the own prose of a parent
  section.
- **metadata block**: an optional fenced `toml` block directly after a section
  heading that holds status and planning information.
- **effective status**: a section's status after inheritance from its
  ancestor sections.
- **platform**: a place the product ships, such as one client of an app,
  declared in `specrail.toml` with the test files that verify it.
- **scope**: the platforms a section's requirements must be verified on,
  from the `platforms` keys and exclusions on it and above it. A section
  without one follows the rules every section did before platforms.
- **cell**: a section on one platform of its scope, with a status and a
  coverage of its own.
- **built**: a section whose effective status is `done` or `unverified`: it is
  in the product, whether or not a test proves it yet. A section with a scope
  is built when any of its cells is.
- **reference form**: `<path> § <number> <title>`, the way a section is named
  everywhere: in references, citations, dependency entries and command
  arguments. When `§` is hard to type, `%` can stand in for it.
- **reference**: a line in a scanned file, `specrail: verifies ` followed by a
  section in reference form, which claims that the nearby test verifies that
  section.
- **reference group**: references on consecutive lines of one scanned file. A
  test's references sit together above it, so a group stands for one test.
- **citation**: a line, `specrail: see ` followed by a section in reference
  form, that names the section without claiming anything about it. It can
  sit in any scanned file, and in a spec file's prose, where a section link
  is a citation too.
- **section link**, **file link**: a Markdown link in a spec file's prose
  whose text names a section in reference form, its path left out for a
  section of the same file, or a spec file by its path.
- **covered**: a leaf named by at least one reference, and a leaf with a
  scope when each of its cells is. Citations cover nothing.

## Requirement keywords

Uppercase requirement keywords are interpreted as described in RFC 2119 and
RFC 8174: only the uppercase forms carry meaning, and a lowercase "must" or
"should" is plain English. Requirements live only in leaves, so context (like
this whole file) and the prose of parent sections are written in lowercase.
