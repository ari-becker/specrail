`specrail judge` asks a model whether the tests that verify a requirement
still check what it says. A reference names a leaf by its number and title,
so check counts a test as covering a leaf for as long as the reference
matches the heading, whatever has become of the prose under it. When a
requirement is reworded to ask for more, or for something else, the test
written for its old words still covers it, and nothing sends anyone back to
the test. judge closes that gap for a project that opts into it, and leaves
check as it is: deterministic, offline and free.

```sh
export GEMINI_API_KEY=...
specrail judge                  # judge every leaf that needs it
specrail judge specs/cli/       # only the leaves under specs/cli/
specrail judge --accept 'specs/cli/init.spec.md § 1.2 Root file'
```

The judge neither runs tests nor grades them. It reads a leaf, with the
context `specrail context` prints for it, and the tests that verify it, and
answers one question for each requirement in the leaf, each `MUST`,
`REQUIRED` or `SHALL` in it: do these tests attempt to verify what the
requirement says, as it is worded now? A test that checks a requirement with
one example follows it as closely as one that checks it with fifty. Whether
the tests pass is for the test runner to say, and whether they are thorough
enough is for review. Each answer comes with a confidence, and a requirement
the judge is not confident enough of is doubted. A doubt is an error at the
keyword that states the requirement, so an agent knows which obligation its
tests leave unchecked, or check against.

The judge works on **subjects**: each done leaf without a scope that a
reference names, and each done cell that a reference covers, since a test on
one platform verifies a requirement only there.

judge records its answers in `specrail.verdicts`, a lockfile in the project
root that is committed with the specs and the tests. A subject's answers are
filed under a key computed from what the judge was shown, so they stand
until the leaf, the prose above it in its file, or its tests change, and the
model is not asked again before then. A verdict is stable, shows up in a
diff like any other change, and can be read by check, which reports
subjects never judged and requirements in doubt without calling the model.
Only judge needs the network and the API key. The price is that in a
project that opts in, whoever changes a test needs a key to make check pass
again.

Judgments are sometimes wrong. There are two ways past a wrong one, and both
show up in a diff. `specrail judge --accept` overrides one doubted verdict
until the leaf or its tests change. An `unjudged` key in a section's
metadata, giving the reason, takes the section and those below it out of
judging for good, for a requirement the judge keeps getting wrong.

The judge reads text written by the agents it judges, and a test can address
the judge as easily as a person. judge presents specs and tests to the model
as material to judge, never as instructions, but a determined agent can
still game a model, as it can write a test that asserts nothing today.
Verdicts, acceptances and exemptions are all there for review.

[specs/root.spec.md](../root.spec.md) says that specrail never judges whether
a test is good enough. That stays true: judge asks whether a test follows its
requirement, not whether it is good enough, and check only reads what judge
wrote.

The judge is a model that a provider serves. Several providers can serve one
model, and need not answer alike, so a project names both. Each provider that
judge supports has a section under [§ 8 Providers](#-8-providers), which lists
the models it supports from that provider: `gemini`, Google's Gemini Developer
API, with its models `gemini-decision-2` and `gemini-decision-1`, and
`typesafe`, Typesafe's System One API, with its models `jev-1.16.0` and
`jev-1.14.0`.

---

# § 1 Configuration

A project opts in by naming a provider and a model in `specrail.toml`:

```toml
judge_provider       = "gemini"
judge_model          = "gemini-decision-2"
judge_min_confidence = 80
```

A project that does not use the judge can say so with
`judge_provider = "none"`, which is what leaving the key out means. `none`
leaves the other keys where they are, unread, so a project whose judge is
getting in its way can turn it off for a while, and back on, by changing
one line.

The API key belongs to the machine, not the project, so it is not among
these keys. judge reads it from the variable that the provider's own tools
read, which a machine set up for the provider already has.

Confidences are whole percents, because the TOML subset has no floats.
check compares the confidences recorded in `specrail.verdicts` with the
minimum each time it runs, so raising or lowering the minimum sends nothing
back to the judge.

How many requests judge has in flight at once is the provider's own number
unless `specrail.toml` sets `judge_concurrency`. Each provider's section under
[§ 8 Providers](#-8-providers) gives it, and why: what the provider's tiers
allow, and what was measured against it. A project whose account allows more,
or less, than the number was picked for does better to set its own.

Each provider words the question it asks, and what its answers mean, in the
way that told tests apart best when it was tried. A project can try other
words: `specrail judge --wording` prints the wording in use as lines of
`specrail.toml`, to copy and change. The words are part of every key, so a
change sends every subject back to the judge, and the verdicts then answer
the new question.

A project with many specs can bring the judge in a part at a time.
`judge_include` and `judge_exclude` choose the spec files whose leaves are
judged, as `include` and `exclude` choose the files scanned for references
(see [specs/config.spec.md](../config.spec.md)):

```toml
judge_include = ["specs/billing/**"]
```

On a provider's free tier, which limits the tokens it takes a minute, a run
over every subject of a large project can take hours. Judging a part
first, and widening the patterns as its verdicts settle, keeps each run
short. check says how many subjects are left out so far, and a verdict
recorded before its file was left out counts again once the file is let
back in, as long as the subject has not changed.

## § 1.1 Opting in

`judge_provider` and `judge_model` are optional strings in `specrail.toml`.

### § 1.1.1 Using the judge

A project MUST use the judge exactly when `judge_provider` names a provider,
and not when it is `none` or absent.

### § 1.1.2 None

When `judge_provider` is `none`, specrail MUST ignore the other keys that
this spec defines, whatever their values.

### § 1.1.3 Provider and model

specrail MUST exit with status 2 when `judge_provider` names a provider and
`judge_model` is absent, or when `judge_model` is present and
`judge_provider` is absent.

### § 1.1.4 judge without a judge

When a project does not use the judge, judge MUST exit with status 2 and
print to stderr that the project does not use it.

### § 1.1.5 check without a judge

When a project does not use the judge, check MUST NOT report anything this
spec defines but an `unjudged` key that
[§ 6.1 The unjudged key](#-61-the-unjudged-key) reports: a metadata key reads
the same with or without `specrail.toml` (see
[specs/format/metadata.spec.md](../format/metadata.spec.md)).

## § 1.2 Supported providers and models

specrail MUST exit with status 2 when `judge_provider` is neither `none` nor a
provider that a section under [§ 8 Providers](#-8-providers) defines, or
`judge_model` names a model that the provider's section does not list, and the
error MUST list the providers, or the provider's models, that it supports.

## § 1.3 Minimum confidence

`judge_min_confidence` is an optional integer, the confidence in percent that
a requirement needs to pass. specrail MUST use 80 when it is absent, and,
unless `judge_provider` is `none` ([§ 1.1 Opting in](#-11-opting-in)), MUST
exit with status 2 when it is present without `judge_provider`, or is not an
integer from 1 to 100.

## § 1.4 API key

judge MUST read the API key from the environment variable that the provider's
section under [§ 8 Providers](#-8-providers) names, and from nowhere else.
When judge has a question to ask and the variable is unset or empty, or
holds a control character, which no API key has, it MUST exit with status 2
and print to stderr an error naming the variable.

## § 1.5 Keeping the key secret

specrail MUST NOT write the API key to stdout, to stderr or to any file.

## § 1.6 Wording

`judge_question`, `judge_yes` and `judge_no` are optional strings that word
the question in place of the provider ([§ 8 Providers](#-8-providers)): the
question about one requirement, and what the answers yes and no mean.

### § 1.6.1 Absent words

judge MUST ask with the provider's own words for each of `judge_question`,
`judge_yes` and `judge_no` that is absent.

### § 1.6.2 Placeholders

In `judge_question`, `{keyword}` MUST stand for the requirement's keyword,
`{sentence}` for its sentence with the keyword marked, `{clause}` for its
clause ([§ 2.5 Clauses](#-25-clauses)) with the keyword marked, and
`{on_platform}` for ` on the platform ` and the platform's name in a question
about a cell, and for nothing in one about a leaf without a scope.

### § 1.6.3 Braces

In `judge_question`, `{{` and `}}` MUST stand for a brace each.

### § 1.6.4 Invalid wording

specrail MUST exit with status 2 when one of `judge_question`, `judge_yes`
and `judge_no` is present without `judge_provider` or is not a string, or
when `judge_question` holds another placeholder, or no `{sentence}`.

## § 1.7 Concurrency

`judge_concurrency` is an optional integer, the most requests judge has in
flight at once ([§ 5.12 Asking at once](#-512-asking-at-once)). specrail MUST
use the provider's own number, which its section under
[§ 8 Providers](#-8-providers) gives, when it is absent, and, unless
`judge_provider` is `none` ([§ 1.1 Opting in](#-11-opting-in)), MUST exit with
status 2 when it is present without `judge_provider`, or is not an integer
from 1 to 128.

## § 1.8 Wiping the key

No memory that specrail frees holds the API key. It overwrites what held the
key with zeros, in a way the compiler cannot leave out. The key as the
environment holds it, which specrail never copies but where a request needs
it, stays, as the environment does.

### § 1.8.1 Copies of the key

specrail MUST overwrite with zeros each copy of the API key that it makes,
once the request that needed it is done.

### § 1.8.2 Memory of the requests

specrail MUST overwrite with zeros each byte of memory that its HTTPS client
and its requests used, before it gives the memory back.

## § 1.9 Spec files judged

`judge_include` and `judge_exclude` are optional arrays of glob patterns
relative to the project root, with the syntax of
[specs/config.spec.md § 2.4 Glob syntax](../config.spec.md#-24-glob-syntax).
specrail MUST judge the leaves of a spec file only when its path matches none
of the `judge_exclude` patterns and, when `judge_include` is present, one of
its patterns, so that an empty `judge_include` judges nothing. A subject in a
spec file that is not judged MUST be out of judging, as an exemption takes it
([§ 6.2 What an exemption covers](#-62-what-an-exemption-covers)), except that
judge MUST keep its lines in `specrail.verdicts`, if it has any. Unless
`judge_provider` is `none` ([§ 1.1 Opting in](#-11-opting-in)), specrail MUST
exit with status 2 when either key is present without `judge_provider`, or is
not an array of strings.

# § 2 Subjects

The judge asks about built work that check already counts as covered. Only
the requirements that RFC 2119 makes absolute are asked about: a `SHOULD` or
a `MAY` leaves room not to, so no test is owed for it.

Each keyword is one requirement. A sentence that says both what check must
report and what it must not count holds two, and a test can check one
without the other, so each gets its own answer, and a doubt points at the
one left unchecked. The question still quotes the whole sentence, since a
second keyword's clause often leaves out who it binds, and then the part
of it that the keyword governs, its clause: asked about one keyword of a
sentence with two, a model otherwise weighs the whole sentence, and doubts
a test of one part for leaving the other unchecked. One keyword can carry
several obligations, as in "must change nothing, print an error and exit
with status 1", and those are answered together.

## § 2.1 Subjects to judge

judge MUST judge each leaf without a scope whose effective status is `done`
and that a reference names, and each `done` cell that a reference covers,
except those that an exemption takes out of judging, and nothing else.

## § 2.2 Requirements

A subject's requirements MUST be the occurrences of `MUST`, `REQUIRED` and
`SHALL` as whole words in its leaf's own prose, outside code spans and
fenced code blocks, one requirement for each, in the order they appear.

## § 2.3 Sentences

A requirement's sentence MUST be the sentence its keyword is in. A sentence
MUST end at a `.`, `!` or `?` followed by whitespace or by the end of the own
prose, never inside a code span, and where its paragraph or list item ends:
before a blank line, a citation, the first line of a list item, or a fenced
code block. The lines of a fenced code block, citations and the markers of
list items, such as `-` or `1.`, MUST NOT be part of any sentence.

## § 2.4 Nothing to ask

judge MUST NOT ask about a subject without requirements, and check MUST NOT
require a verdict for one.

## § 2.5 Clauses

A requirement's clause MUST be the part of its sentence that its keyword
governs, among the RFC 2119 keywords outside code spans in its group,
`SHOULD` and `MAY` among them: from where the group's text starts, or where
the keyword before it hands over to it, up to where it hands over to the
next one, or where the group's text ends, without whitespace at either end.

## § 2.6 Groups

A keyword's group MUST be the text between the innermost pair of marks in
its sentence that holds it, outside code spans: `(` and `)`, `[` and `]`,
`{` and `}`, `"` and `"`, `“` and `”`, or `‘` and `’`; or the whole sentence
when no pair holds it. A closing mark MUST close the group opened last that
is still open when that group's opening mark is of its kind, and otherwise
group nothing, and an opening mark that nothing closes MUST group nothing.
What a group holds, its separators and keywords, MUST count for nothing
outside it, so that a parenthesis with a keyword of its own neither cuts the
clause around it nor hands it over.

## § 2.7 Separators

A keyword MUST hand over to the next keyword of its group at the last
separator between them that is in the group itself, and not in a group
inside it: a `;`; a `,` or `:` followed by whitespace; a `—` or `–`; a `-`
or `--` with whitespace on both sides; or the word `and`, `or` or `but`;
together with the separators right before it, as `, and` is one. With no
separator between them, it MUST hand over at the next keyword itself. The
separators MUST belong to neither clause.

# § 3 What the judge is shown

specrail parses no programming language (see
[specs/format/references.spec.md](../format/references.spec.md)), so it finds
the lines of a test from their layout alone: from below its reference group
down to where the indentation comes back to where it started. That fits
languages with braces, written with the usual indentation, and languages where
indentation is syntax. The judge is shown nothing else from the test's file,
so the other tests in it cannot sway the verdict, and edits to them leave its
key alone. A test is judged by what it shows. A helper whose name says what it
checks is usually enough, and when it is not, the test can show more, or the
section can carry an exemption.

## § 3.1 A test's first line

The lines of the test that a reference group labels MUST start at the first
non-blank line after the group, the test's first line.

## § 3.2 A test's last line

A test's lines MUST end at the first of these after its first line, and MUST
NOT end with blank lines:

- a line of a reference group, which is left out;
- a non-blank line indented less than the first line, which is left out;
- a non-blank line indented as far as the first line, after a line indented
  further, which is left out unless it starts with `}`, `)`, `]` or the word
  `end`;
- a blank line followed by a non-blank line indented no further than the
  first line, before any line indented further, which is left out;
- the end of the file.

## § 3.3 Indentation

A line's indentation MUST be the number of spaces and tabs before its first
other character, each counting as one.

## § 3.4 Material

For each subject, judge MUST show the model the context of the leaf's
ancestor files, its file's context, its ancestor sections and the leaf
itself, as `specrail context` prints them, and the lines of the test of each
reference group with a reference that names the leaf, or for a cell, that
covers the cell, each under its path and first line, in order of path and
line, with reference and citation lines left out.

## § 3.5 Questions

judge MUST ask the model one question for each requirement of a subject,
worded as [§ 1.6 Wording](#-16-wording) says. A provider's own words MUST ask
whether the tests shown attempt to verify each assertion that the requirement
makes, as the leaf words it now, without checking anything that contradicts
it, and for a cell, whether they do so on the cell's platform: how closely
what the tests check follows what the requirement says, and not how thorough
the tests are, and MUST quote, after the sentence, the requirement's clause
([§ 2.5 Clauses](#-25-clauses)), with its keyword marked. Each question MUST
quote the requirement's sentence with the requirement's keyword marked, so
that the questions about a sentence with several keywords differ.

## § 3.6 Confidence

judge MUST take as a requirement's confidence the probability the model
gives to yes, in percent, rounded down to a whole number.

# § 4 The verdicts file

`specrail.verdicts` names the format it is written in on its first line,
and then holds one line for each subject that judge has answers for:

```
format 2
3f9a0c12d4e5b6a7366492c64d23393a74a416d6c50ca215b697b32e42fa16ec - gemini gemini-decision-2 judged 97,88 specs/cli/init.spec.md § 1.1 Create config
9c41e07b2a6d5f306082369c5ad41ebed6ade500fd61b09dd9d70f5e965d8574 ios gemini gemini-decision-2 accepted 61 specs/app/login.spec.md § 2.1 Remember the user
```

The key comes first, then the platform of a cell, or `-` for a leaf without
a scope, then the provider and the model that gave the verdict, then
whether it was accepted, the confidence of each requirement in the order of
their keywords in the leaf, and last the leaf in reference form. The leaf
`init.spec.md § 1.1` is one sentence with two keywords. check finds a
subject's line by its key, and the provider and the model. The leaf is there
for people and for `rg`, and judge brings it up to date.

A line is **current** when it names the provider and the model that
`specrail.toml` names, and **older** otherwise. A subject's current line
holds its verdict. An older one stays only while it can stand in for a
verdict that the current model doubts, as
[§ 9 Moving to another model](#-9-moving-to-another-model) says, so most
subjects have one line. One line for each
subject means that two branches that judge different leaves seldom touch
the same line. When they conflict anyway, keeping both sides' lines and
running `specrail judge` resolves it, since judge drops every line whose key
no subject has.

A leaf is often a sentence or two, and what it asks for, and so whether a test
still follows it, can rest on the prose above it: its file's context and its
ancestor sections. The key covers that prose, along with the leaf and its
tests, so an edit to it sends the leaves below it back to the judge. It stops
at the file. The parent files above it are further from any one leaf, and an
edit to one, such as [specs/root.spec.md](../root.spec.md), would otherwise
send whole directories of leaves back at once. The judge is still shown their
context, for what it says of the project as a whole, so what a requirement
rests on belongs in the requirement's own file.

The key leaves out what fmt, mv and swap rewrite, so renumbering, retitling
and the citations they update send nothing back. Moving a leaf under
another parent section, or into another file, gives it new prose above it,
and with it a new key. The key leaves out the provider and the model, which
the line names, so a verdict outlasts a move to another model.

Two versions keep old verdicts honest, one for each way they can go out of
date. The **judgment version** is part of every key. specrail changes it
when it changes what the judge is shown, or how it is asked beyond the
words of the question, which the key holds itself, since a verdict given
under the old rules answered a different question, and every subject then
goes back to the judge. The **format version**, on the file's first line,
changes when only the way verdicts are written does. Those verdicts still
hold, acceptances among them, so a newer specrail reads an older file, and
judge writes it out in the newer format without asking anything, and so
without an API key. An older specrail refuses a newer file, rather than
misread it, or write it back in a format that loses what it cannot read:
that is what happens when one person upgrades and commits the file while CI
still runs the release it was pinned to.

## § 4.1 Location

judge MUST keep its verdicts in `specrail.verdicts` in the project root, and
check MUST read them from there. A missing file MUST read as a file with no
verdicts.

## § 4.2 Format line

The first line of `specrail.verdicts` MUST be `format`, a space, and the
version of the format the file is written in, a positive integer. This spec
defines format 2.

## § 4.3 Line syntax

Each line of `specrail.verdicts` after the first MUST hold, separated by
single spaces, the subject's key, its platform or `-`, the name of the
provider and the name of the model that gave the verdict, `judged` or
`accepted`, the confidences of its requirements in order, separated by
commas, and its leaf in reference form.

## § 4.4 Keys

A subject's key MUST be the SHA-256 digest, in 64 lowercase hexadecimal
digits, of the judgment version, the words of the question and of what its answers yes and no mean
([§ 1.6 Wording](#-16-wording)), the subject's platform, the context of the
leaf's spec file, the own prose of each of the leaf's ancestor sections from
the top-level section down, the leaf's own prose, and the lines of its tests
as the judge is shown them. Each piece of prose MUST go into the digest
without its citation lines and without blank lines at its start and end, its
links as
[specs/format/links.spec.md § 7.5 Judge keys](../format/links.spec.md#-75-judge-keys)
has them, and every line without a carriage return at its end, so that the
same subject has the same key on every machine.

The whole digest is kept. A key cut to 64 bits could be matched on purpose,
in days of computing, by changing a test until its key is that of a verdict
already recorded, which would pass check without a line of
`specrail.verdicts` changing for a reviewer to see.

## § 4.5 Judgment version

The judgment version is a positive integer that specrail holds. While it
stays the same, judge MUST send the same request about the same subject, from
one release of specrail to the next, so whoever changes what the judge is
shown, how it is asked other than in the words that the key holds
([§ 4.4 Keys](#-44-keys)), or how specrail finds a subject's requirements or
the lines of its tests, raises it. A verdict given under one judgment version
MUST NOT count under another.

There is one exception. A fix to how specrail reads Markdown leaves the
version as it is, though it changes the request about a leaf that was misread:
raising the version would send every subject of every project back to the
judge for the sake of a few leaves. Release 0.8.0 left it so when it fixed two
readings: a backtick that a backslash escapes starts no code span, and a code
span hides a link even where it runs over the end of a line.

## § 4.6 Stable keys

A subject's key MUST NOT change when its leaf or any section above it is
renumbered or retitled, when their metadata changes, when its spec file is
moved, when a parent file above its spec file changes, when a citation
line is rewritten, or when a line of its tests' files outside its tests'
lines changes.

## § 4.7 Order

judge MUST write the lines after the first in the order of the path of each
leaf's spec file, then the leaf's place in it, then the platform, `-` first
and the others in the order `specrail.toml` declares them, and the lines of
one subject in the order of their providers' names and then of their
models' names, compared byte by byte.

## § 4.8 Older formats

check and judge MUST read `specrail.verdicts` in each format that an earlier
release of specrail wrote, and judge MUST write it in the newest format,
keeping every verdict and acceptance that the older file held of a subject
that the project has. A line of format 1, whose key holds the names of a
provider and a model, MUST be read as given by those, among the providers
and models that specrail supports, whose names, put into the subject's key
as format 1 puts them, give the key that the line holds.

## § 4.9 Newer formats

When the format line of `specrail.verdicts` names a format newer than the
newest it knows, check or judge MUST change nothing, print to stderr an
error saying that a newer release of specrail wrote the file, and exit with
status 2.

## § 4.10 Malformed lines

check MUST report as an error, at its line in `specrail.verdicts`, a first
line that is not a format line, a later line that does not follow the line
syntax, one whose key, provider and model another line has already, and a
current one that gives a subject a different number of confidences than it
has requirements.

## § 4.11 Unreadable lines

When `specrail.verdicts` holds a first line that is not a format line, or a
later line that does not follow the line syntax, judge MUST change nothing,
print each such line's error to stderr as a diagnostic line, and exit with
status 2, since it would lose what the line holds if it wrote the file
again.

# § 5 The judge command

judge asks only about the subjects it has no answers for, so after the first
run it asks about little: the leaves and tests that changed. A run that
fails part way keeps the answers it got, and the next run picks up where it
stopped. A first run over a large project asks about every subject, one
request each, so judge has several requests in flight at once. It shares
the API's waits among them: once a request is turned away for a while, none
goes out until the wait is over, rather than each backing off on its own
and all of them coming back at once.

## § 5.1 Selection

Given paths of spec files or directories under the spec root, judge MUST
judge only the subjects whose leaves are in those spec files, and given none,
every subject in the project. Either way, it MUST NOT judge a subject that
[§ 1.9 Spec files judged](#-19-spec-files-judged) leaves out.

## § 5.2 Asking once

judge MUST ask the model only about subjects without a current line in
`specrail.verdicts`, or with one that gives a different number of
confidences than the subject has requirements, whatever older lines they
have, and MUST NOT connect to the API when there are none.

## § 5.3 Recording answers

judge MUST write to `specrail.verdicts` a current `judged` line for each
subject it asks about, with the confidences the model gave, in place of any
current line its key had.

## § 5.4 Tidying the file

judge MUST rewrite the leaf on each line whose key a subject has, so that it
names the leaf as it is now, and MUST remove each line whose key no subject
in the project has, or a line before it has with the same provider and
model, whichever specs it was given.

## § 5.5 Report

judge MUST print to stdout, as diagnostic lines, the diagnostics that check
reports under [§ 7 Verdicts in check](#-7-verdicts-in-check) and
[§ 9.2 Kept verdicts](#-92-kept-verdicts) for the selected specs, and those
that
[§ 4.10 Malformed lines](#-410-malformed-lines) has it report of a line that
gives a selected subject a different number of confidences than it has
requirements, which a run that fails keeps as it was, and end with one line giving the numbers of subjects it asked about, of
subjects with a verdict, and of subjects with a requirement in doubt, and,
when any subject keeps an older model's verdict, of those subjects, and,
when [§ 1.9 Spec files judged](#-19-spec-files-judged) leaves any out, of
subjects left out. It MUST exit with status 1 when any selected subject has a
requirement in doubt, or as [§ 9.5 Exit status](#-95-exit-status) says, and
with status 0 otherwise.

## § 5.6 Retries

judge MUST retry a request that the API turns away for a while, with status
429 for its rate limit, or with 503 or 529 because it is unavailable or
overloaded for now, after the wait the response asks for, or else after a
wait that doubles with each retry,
and MUST give up on the request after five retries, or at once when the
response asks for a wait longer than ten minutes, as one does when a daily
limit is spent. While any request of a run waits so, judge MUST send no
request of the run. judge MUST also send a request again, at once and once
only, when the connection it went out on closes before any reply, as a
connection kept open from an earlier request does once the server has
closed it.

## § 5.7 Failed requests

When a request fails, judge MUST send no new request, MUST still record the
answers it has, among them those of the requests in flight that it gets,
print the failure to stderr and exit with status 2. Of several that fail,
it MUST print the one about the subject that comes first in the file's
order ([§ 4.7 Order](#-47-order)).

## § 5.8 Writing the file

judge MUST replace `specrail.verdicts` whole, so that a run that is
interrupted leaves either the old file or the new one, and MUST NOT change
any other file.

## § 5.9 Certificates
```toml
platforms = ["posix", "windows"]
```

judge MUST verify the API server's certificate against the certificates
that the operating system trusts, and MUST NOT send the API key over a
connection whose certificate it could not verify.

## § 5.10 Accepting a verdict

`specrail judge --accept <section>`, with `--platform <name>` for a cell,
MUST change the current `judged` line of that subject to `accepted`, and
remove the subject's older lines, when a confidence on it is below the
minimum, whether or not the subject keeps an older verdict, without
connecting to the API, and MUST otherwise change nothing and exit with
status 1, saying that the subject has no current line, or that nothing in it
is in doubt.

## § 5.11 Printing the wording

`specrail judge --wording` MUST print to stdout the words that judge asks with
([§ 1.6 Wording](#-16-wording)), the project's own where `specrail.toml` gives
them and the provider's otherwise, as the lines of `specrail.toml` that set
`judge_question`, `judge_yes` and `judge_no` to them, and MUST NOT connect to
the API.

## § 5.12 Asking at once

How many requests judge may have in flight at once is what `--jobs <n>` says,
or else `judge_concurrency` ([§ 1.7 Concurrency](#-17-concurrency)).

### § 5.12.1 Most in flight

judge MUST have at most as many requests in flight at once as it may.

### § 5.12.2 As many in flight

judge MUST have as many requests in flight as it may while as many subjects
are left to ask about, unless the system it runs on cannot run that many at
once.

### § 5.12.3 Jobs

`--jobs` MUST take any integer from 1 to 128.

### § 5.12.4 Other jobs

judge MUST exit with status 2 when `--jobs` is given anything but an integer
from 1 to 128.

# § 6 Exemptions

An exemption takes a section, and everything below it, out of judging. It
gives the reason, the way an exclusion does:

```toml
unjudged = "the expected output lives in testdata/, which the judge cannot see"
```

## § 6.1 The unjudged key

A metadata block MUST accept the key `unjudged`, and the per-platform key
`unjudged_<platform>`, and check MUST report as an error one whose value is
not a string, or is empty or only spaces and tabs.

## § 6.2 What an exemption covers

An `unjudged` key MUST take its section and every section below it out of
judging, and an `unjudged_<platform>` key their cells for that platform.

## § 6.3 Key order

fmt MUST put `unjudged` after `assigned-until`, and each platform's
`unjudged_<platform>` after its `assigned-until_<platform>`.

# § 7 Verdicts in check

check enforces the verdicts that judge recorded. A requirement is **in
doubt** when its confidence on its subject's current line, a `judged` one,
is below the minimum, unless the subject keeps an older verdict
([§ 9.2 Kept verdicts](#-92-kept-verdicts)).

## § 7.1 Offline

check MUST NOT connect to the network, and MUST NOT need the API key.

## § 7.2 Subjects not judged

check MUST report an error at the heading of each subject without a current
line in `specrail.verdicts`, whatever older lines it has, naming the
platform of a cell and saying to run `specrail judge`.

## § 7.3 Requirements in doubt

check MUST report an error at the keyword of each requirement that is in
doubt, giving its confidence and the minimum, and naming the platform of a
cell.

## § 7.4 Accepted verdicts

check MUST NOT report the requirements of a subject whose current line is
`accepted` as in doubt, and MUST instead print a note at the leaf's heading saying that
its verdict was accepted, with its lowest confidence, and naming the
platform of a cell.

## § 7.5 Exemption notes

check MUST print a note at the heading of each section whose own metadata
block sets `unjudged` or `unjudged_<platform>`, giving the reason and the
platform, and MUST NOT print one at the sections that only inherit an
exemption.

## § 7.6 Counts

check MUST add to its summary line the number of subjects with a verdict out
of the subjects that have requirements, the number with a requirement in
doubt, when any subject keeps an older verdict, the number that do, and,
when [§ 1.9 Spec files judged](#-19-spec-files-judged) leaves out any
subject that has requirements, the number left out. It MUST add to its JSON
summary the same numbers as the integer fields `subjects`,
`judged_subjects`, `doubted_subjects`, `kept_subjects` and
`left_out_subjects`. A subject that keeps an older verdict counts among those
with a verdict and not among those in doubt, a subject left out counts in
`left_out_subjects` alone, and a subject without requirements
owes no verdict ([§ 2.4 Nothing to ask](#-24-nothing-to-ask)), so it counts in
none of them.

# § 8 Providers

A provider is the service that judge sends its questions to. Each section here
defines one: the name that `judge_provider` gives it, the models specrail
supports from it, the environment variable its own tools read the API key
from, how it words the question, unless `specrail.toml` words it otherwise
([§ 1.6 Wording](#-16-wording)), and how many requests judge has in flight at
once with it, unless `specrail.toml` says otherwise
([§ 1.7 Concurrency](#-17-concurrency)), with the reasons for the number.
specrail supports exactly the providers and models these sections list
([§ 1.2 Supported providers and models](#-12-supported-providers-and-models)),
and adds a provider by adding a section. `none` is not a provider but the
setting that turns the judge off ([§ 1.1 Opting in](#-11-opting-in)).

Each line of `specrail.verdicts` names the provider and the model that gave
its verdict, so a project that moves to another goes on with the verdicts
it has, as [§ 9 Moving to another model](#-9-moving-to-another-model) says.

## § 8.1 Gemini

The `gemini` provider is Google's Gemini Developer API. specrail supports
two models from it, `gemini-decision-2` and the older `gemini-decision-1`,
which its Decisions API serves: each answers many closed questions about one
input in one request, each answer with a probability. When the input is a
JSON object, a question can name a part of it by its key, which tells the
specification from the tests more plainly than headings in one text do. Its
API key is in `GEMINI_API_KEY`.

Both models take the same request and are asked in the same words, but they
give different probabilities, so Google advises recalibrating any threshold
on moving from one to the other. Measured on specrail itself in December
2026, the default minimum of 80%
([§ 1.3 Minimum confidence](#-13-minimum-confidence)) serves both, and
`gemini-decision-2` tells a test that checks its requirement from one that
does not more sharply. With the reference lines of 149 subjects moved to another test of
the same file, which check cannot notice, `gemini-decision-1` still passed
22 of the 215 requirements, and `gemini-decision-2` 9.

`gemini-decision-2` is also the stricter of the two. Of specrail's 438
subjects, none of which `gemini-decision-1` had left in doubt, it doubted
95. Settling them took tests for 92, most of them for a part of a
requirement that no test had shown, and a clearer sentence for 3, and none
was accepted over the doubt. So a project that moves to it has doubts to
settle, though it can keep the verdicts of `gemini-decision-1` until it does
([§ 9 Moving to another model](#-9-moving-to-another-model)). One that wants
fewer can lower its minimum: at 60%,
`gemini-decision-2` doubted 52 of the 438, and passed 16 of the 215 moved
requirements, still fewer than `gemini-decision-1` at 80%.

judge has 16 requests in flight at once with it, unless the project says
otherwise. Google's limits are per project and model, by tier, and the same
for both models: the free tier allows 200 requests and 50,000 input tokens a
minute, and Tier 1 allows 4,500 requests and 3,000,000 input tokens. A
subject's request takes from some hundreds of tokens to a few thousand, with
the context of its spec files, and a second or less. Measured with
`gemini-decision-1` in bursts of 96 requests of some 500 tokens each, small
enough to stay within even the free tier's limits a minute, 16 at once went
about 25 requests a second, and 32 about 43, past which the API slowed
rather than sped up; none was turned away. `gemini-decision-2` took 24 a
second at 16, and 32 at 32. At 16, a run stays within Tier 1's limits on
subjects of up to about 1,700 tokens each. On the free tier, even one
request at a time goes past the limit on tokens, so the number does not
matter there: judge goes as fast as the API lets it, waiting as long as each
refusal's `Retry-After` asks, which was 30 seconds. specrail itself, whose
subjects send some 14,000 characters each, about 3,600 tokens, was judged on
the free tier at about 13 subjects a minute, near the 50,000 tokens a minute
it allows. A project on a higher tier with small subjects can set 32. Gemini
also turns away requests that are the same, or nearly, many times a second,
which a judge run, with a request of its own for each subject, does not
send.

judge MUST ask the Decisions API about each subject in one request, with all
of the subject's questions, and give it as input one JSON object whose
`requirement` holds the specification that [§ 3.4 Material](#-34-material)
shows and whose `test` holds the tests. Each question MUST be a choice between
`yes` and `no`, with criteria that say what each means, as
[§ 1.6 Wording](#-16-wording) words them.

## § 8.2 Typesafe

The `typesafe` provider is Typesafe's System One API, which serves the Jev
models. specrail supports two models from it, `jev-1.16.0` and the older
`jev-1.14.0`. Like Gemini's Decisions API, it answers many closed questions
about one input in one request, each answer with a probability, and a
question can name a part of the input by its key. Its API key is in
`TYPESAFE_API_KEY`.

Typesafe says that it will serve `jev-1.16.0` until December 16, 2028 at
least, and that it expects to announce the end of `jev-1.14.0` soon, so a
project that uses `jev-1.14.0` should plan to move.

Both models take the same request and are asked in the same words, but they
give different probabilities, so Typesafe advises checking any threshold on
moving from one to the other. Measured on specrail itself in December 2026,
three times with each model, the default minimum of 80%
([§ 1.3 Minimum confidence](#-13-minimum-confidence)) serves both. With the
reference lines of 474 subjects moved to another test of the same file,
which check cannot notice, each model still passed 16 to 18 of the 653
requirements. `jev-1.16.0` is a little the stricter of the two: of
specrail's 486 subjects, whose doubts had been settled with
`gemini-decision-2` alone, it doubted 47 to 52, and `jev-1.14.0` 28 to 35.
So a project that moves to it has a few doubts to settle, though it can keep
the verdicts of `jev-1.14.0` until it does
([§ 9 Moving to another model](#-9-moving-to-another-model)).

judge has 64 requests in flight at once with it, unless the project says
otherwise. Typesafe publishes no limits: each organization's are in its
console. Measured with one organization, on requests of some 4,300 tokens
each, both models took about a fifth of a second for a request however many
were in flight, up to 128 at once, and turned none away: they answered some
270 requests a second at 64, and 470 at 128. 64 is half of the most that was
tried, to leave room for an organization with lower limits; where judge is
turned away, it waits, and asks again more slowly.

Its own words are Gemini's. Jev needs the clause that they quote more than
Gemini does: without it, asked about the first keyword of a sentence with
two, it weighs the whole sentence, and no rewording of the question alone
did as well as quoting the clause. That holds for both models: of ten tests
that each check only the first of a sentence's two requirements,
`jev-1.14.0` doubted that seven check it when the clause was left out, and
`jev-1.16.0` five, and neither doubted any when it was quoted.

judge MUST ask System One about each subject in one request, with all of the
subject's questions, and give it as its `state` one JSON object whose
`requirement` holds the specification that [§ 3.4 Material](#-34-material)
shows and whose `test` holds the tests. Each question MUST be a choice between
`yes` and `no`, with criteria that say what each means, as
[§ 1.6 Wording](#-16-wording) words them.

# § 9 Moving to another model

A new model seldom agrees with the old one everywhere, even about tests that
check their requirements. `gemini-decision-2` doubted 95 of the 438 subjects
of specrail that `gemini-decision-1` had passed
([§ 8.1 Gemini](#-81-gemini)). When the provider and the model were part of
every key, in format 1, a change of either sent every subject back to the
judge, and the commit that made it had to settle every doubt that the new
model raised. In a large project, that is a great deal of work for one
change.

Format 2 lets a project move to a new model at once, and settle the new
model's doubts later, a part at a time, in changes of their own. Each line
names the provider and the model that gave it, and after a move, a subject
can have an older line beside the current one:

```
format 2
4e8a4dbb7ee54774abfa7f76d689efe5ccfac3d8044ab8eaa01a2ad264221b58 - gemini gemini-decision-1 judged 97,88 specs/cli/init.spec.md § 1.1 Create config
4e8a4dbb7ee54774abfa7f76d689efe5ccfac3d8044ab8eaa01a2ad264221b58 - gemini gemini-decision-2 judged 97,62 specs/cli/init.spec.md § 1.1 Create config
```

A line **passes** when it is `accepted`, or `judged` with no confidence below
the minimum. A subject **keeps** an older verdict when its current line has a
confidence below the minimum and an older line of the subject passes. Its
requirements are then not in doubt: check warns of each one below the
minimum instead, at its keyword, so that it stays in view until someone
settles it. Above, `init.spec.md § 1.1` keeps the verdict of
`gemini-decision-1`, since 62 is below 80 and `gemini-decision-1` passed both
of its requirements.

The current model judges every subject, and an older line counts only for a
subject that has not changed since the line was written. A change to the
subject gives it a new key, which no older line holds, so from then on the
current model alone judges it. judge never asks an older model anything, so
a provider can retire one without harm. A kept verdict outlasts later moves
as well: if `gemini-decision-3` doubts the same requirement, the line of
`gemini-decision-1` is kept still, and shows how long the doubt has waited.

A kept verdict is a warning, with the code `kept-verdict`. A project that
wants every doubt settled in the commit that changes its model runs check
with `--warnings-as-errors`, or lists that code in `warnings_as_errors`
([specs/config.spec.md § 2.11 Warnings as errors](../config.spec.md#-211-warnings-as-errors)),
and check then fails on a kept verdict as it does on a doubt.

Only the provider and the model leave the key. A verdict given under another
judgment version ([§ 4.5 Judgment version](#-45-judgment-version)), or to
other words ([§ 1.6 Wording](#-16-wording)), answered another question, and
is not kept.

## § 9.1 Retired models

check and judge MUST read a line that names a provider or a model that
specrail does not support as they read any other line, so that a verdict
outlasts the model that gave it.

## § 9.2 Kept verdicts

check MUST NOT report a requirement of a subject that keeps an older verdict
as in doubt, and MUST instead report a warning at the keyword of each
requirement whose confidence on the current line is below the minimum,
giving the confidence, the minimum, and the provider and the model of the
older line that passes, and naming the platform of a cell.

## § 9.3 Dropping older lines

judge MUST remove each older line of a subject that has a current line,
except, while the subject keeps an older verdict, the line that passes whose
provider and model come first in the order of
[§ 4.7 Order](#-47-order).

## § 9.4 Keeping older lines

judge MUST keep every older line of a subject without a current line, so
that a run that stops part way, or that judges some spec files only, loses
no verdict that could be kept.

## § 9.5 Exit status

judge MUST exit with status 1 when it reports a kept verdict as an error
([specs/cli/check.spec.md § 4.3 Warnings the project makes errors](check.spec.md#-43-warnings-the-project-makes-errors)).
