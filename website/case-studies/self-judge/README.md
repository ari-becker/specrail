# specrail, judged by specrail

On 11 December 2026, specrail's judge was run over specrail's own specs and
tests for the first time. It used Gemini's `gemini-decision-1`, on the free
tier, with the default minimum confidence of 80%. The run was over commit
`07ffe87`, with the changes committed together with this record. The run
itself called for those changes: a retry, and corrected figures in
judge.spec.md § 5.6 and § 8.1, two leaves that none of the doubts
concerns.

Every one of specrail's 356 done leaves was covered: `specrail check`
passed with each leaf claimed by a test. The judge asked of each of the 357
subjects (the leaves, and both platform cells of one) whether its tests
attempt to verify what each requirement says, as it is worded now, and
doubted **52 requirements in 48 subjects**. Each is a requirement that
check counted as covered, and that the judge thought its tests do not
check, or not visibly.

By the end of the same day, **no requirement was in doubt, and none had
been accepted over the judge's doubt**. Every doubt was
settled by a test or by clearer wording in a spec. The sections below tell
how.

`doubts.json` holds each of the first run's doubts:

- `spec`, `section`, `title`, `line`, `column`: the leaf, and where its
  doubted keyword is;
- `keyword`, `platform`: the keyword, and for a cell its platform;
- `confidence`: how sure the judge was, in percent, that the tests verify
  the requirement;
- `marked_line`: the keyword's line, with the keyword marked as the judge
  saw it;
- `leaf`: the leaf's text;
- `tests`: each test whose reference names the leaf, at the line its code
  starts, with the lines the judge was shown, from below its reference
  lines down to where its indentation closes. These were checked, byte for
  byte, against what specrail put in each request;
- `classification`, `remedy`, `note`: what the doubt turned out to be once
  reviewed, and what would settle it;
- `resolution`: what settled it.

A doubt's classification is one of:

- `gap`: no test checks the part of the sentence the keyword governs, or a
  real piece of it, even counting code the judge was not shown;
- `unseen`: a test checks it, but through code the judge was not shown,
  such as a fixture or a helper, or a test that does not claim the leaf;
- `misjudged`: the code the judge was shown plainly checks it;
- `drift`: the spec and the tested behavior disagree.

Its remedy is `test` (add or extend a test), `show` (make the check visible
to the judge, in the test that claims the leaf), `spec` (fix the spec's
wording), or `none`.

The doubts fall by confidence as follows: 8 under 20%, 4 from 20% to 39%,
11 from 40% to 59%, and 29 from 60% to 79%, just under the minimum.

## What the doubts turned out to be

Each doubt was reviewed against the whole codebase, not just the lines the
judge was shown:

| Classification | Doubts | Median confidence |
| --- | --- | --- |
| `gap`: nothing tests it | 23 | 72% |
| `unseen`: tested, out of the judge's sight | 21 | 50% |
| `drift`: the spec and the code disagree | 3 | 74% |
| `misjudged`: the judge was wrong | 5 | 76% |

47 of the 52 doubts pointed at something real.

**Gaps.** Here coverage counting was satisfied by a test that checks part
of a leaf. `claim` § 1.12 requires both a line on stdout and errors on
stderr, and its test checks only the line. Other gaps are failures that no
test makes happen: two requests failing at once, or a write failing while
rm also deletes a file. A third kind is a step that no test can tell is
missing: no test notices if check stops sorting its diagnostics, because
they already come out in order.

**References that slid.** Five of the unseen doubts are context.spec.md
§ 2.1 to § 2.5. Their reference lines once stood above the test that
checks them. Commit `1cb34bf` added a test for cells, and its two
reference lines, in the middle of that group. The claims for § 2.1 to
§ 2.5 have sat above the cells test ever since, while the test that
checks them sits below it. check still counted each leaf as covered,
since each was still referenced. The judge, shown the test the claims
now sit on, was between 21% and 71% sure. Commit `073f895` did the same to
spec-files.spec.md § 3.1.

**Unseen.** The rest of the unseen doubts are checks that are real but
were out of the judge's sight. They depend on fixture constants or helper
functions, or they are in tests that claim another leaf. For each one, the
remedy is to make the claiming test show what it checks.

**Drift.** In these three, the spec says one thing and the code does
another. Here the doubt was about the spec's wording more than the tests.
The spec asks for an exclusion's reason not to be empty, while specrail
rejects blank ones. The spec's rules for opening and closing fenced code
blocks leave out what specrail does with backticks and indented
closers.

**Misjudged.** In these five, the shown test plainly checks the
requirement, and every one was rated 63% or more. One is a clause test,
whose expected clauses exclude a separator by leaving it out, which the
judge did not count as checking it.

The run took 27 minutes, nearly all of it waiting. The free tier allows
50,000 input tokens a minute, and a subject of specrail's sends some 14,000
characters, about 3,600 tokens, with the context of its spec files. In the
run's last 20 minutes, Gemini turned requests away 39 times, asking judge to
wait 30 or 59 seconds each time, which it did.

The run also found a bug in the judge itself. After 97 subjects, one
request failed with `HttpConnectionClosing`, because the server had closed
a connection kept open from an earlier request. judge now sends such a
request again, once, on a new connection (judge.spec.md § 5.6), and the
run picked up where it stopped, as verdicts already recorded are not asked
about again.

## Settling the 47

Five Claude agents worked through the 47 real doubts in parallel, each on
its own source files, by the remedies above. Every new test was watched
failing against an implementation broken on purpose, and the
implementation was then restored exactly. The resolution of each doubt is
in `doubts.json`; in short:

- The slid references went back above the tests that check them.
- New tests covered the gaps, such as claim's retries against a conflicting
  claim, a release that loses a race, two requests failing at once, and a
  failed write while rm or mv also deletes or moves a file.
- Tests that relied on fixtures or helpers the judge could not see now
  write their inputs inline, or the tests that do check a leaf now claim
  it.
- The specs now say what specrail does: an exclusion's reason must not be
  blank, fences follow CommonMark, and judge.spec.md § 4.8 Older formats is
  planned until a format other than the first exists.

Breaking the code on purpose also showed how thin some of the old
coverage was. With check's sorting of its diagnostics taken out, or
judge's filter on what it reports, the tests still passed. They passed
too with two of the changes on a diff line swapped. rm's test of failed
writes still passed when files were deleted before the writes were
staged. Writing the new tests also found three more places where a spec
and specrail disagreed. mv § 2.12 promised a refusal that cannot arise,
so it was taken out of the spec. diff's opening example showed a line that
diff can never print, a retitled section also reworded. judge.spec.md § 6.1
had the same rule about blank reasons as the drift above.

## The second run

The fixes changed 70 subjects, and judge asked about them in 5 minutes,
with 14 requests turned away. One, diff § 3.4, was given up after six
refusals and asked about again later. The 47 fixes left 12 requirements in
doubt:

| Leaf | First run | Second run |
| --- | --- | --- |
| claim § 1.12 Output | 1% | 64% |
| claim § 1.13 Claims on a platform | 76% | 76% |
| claim § 2.3 Output | 2% | 60% |
| diff § 4.4 Exit status | passed | 63% |
| judge § 2.7 Separators | 77% | 77% |
| judge § 4.5 Judgment version | 78% | 64% |
| judge § 5.5 Report | 72% | 49% |
| judge § 5.8 Writing the file | 64% | 27% |
| rm § 5.5 Report | 8% | 72% |
| skill § 1.1 Output | 78% | 78% |
| metadata § 4.1 Status values | 56% | 78% |
| spec-files § 3.2 Heading lines | 63% | 63% |

The three "Output" and "Report" leaves rose from under 10% to the 60s and
70s once their claiming tests also checked errors on stderr, but no
further. diff § 4.4 had passed before, and its test gained only a comment,
which was enough to have it asked about again. judge § 5.8's test compared
one other file with what it was before the run. Comparing every other file
of the project settled it on the spot.

## Reviewing the rest, one at a time

The maintainer then went through the remaining 11 doubts one at a time.
Each could be settled by a change or accepted. In the end, none was
accepted.

The first, claim § 1.12, says that claim prints one line on success and
its errors to stderr. Two tests claimed it, neither of them about it. The
maintainer's view was that a requirement checked in passing, among other
requirements, is not plainly checked, and that a test only about where
claim's errors go would settle it. It did. The same kind of test settled
claim § 2.3, rm § 5.5 and diff § 4.4, and an assertion that a claim on a
platform sets no plain `assigned` key settled claim § 1.13.

The maintainer then asked whether keys of 16 hexadecimal digits were long
enough. Against accidents they were, but not against a weakened test
changed until its key matched any verdict already recorded, which would
take days of computing and pass check with no line of `specrail.verdicts`
changing. Keys became the whole SHA-256 digest, and every subject was asked
about again.

## The third run

The third run took 27 minutes again, with 64 requests turned away and one
given up and asked about again. It left 9 requirements in doubt. Seven
subjects had come out on the other side of 80% with the same prose and the
same tests as before, at most moved down their files. check § 1.2, claim
§ 1.15, claim § 2.4, fmt § 3.2 and lsp § 1.7 had passed, and now were
between 65% and 79%. judge § 2.7 and § 5.5 had been in doubt, and now
passed.

The maintainer's view was that this is to be expected of a decision model.
A threshold will always have inputs that land on either side of it from
one run to the next. The judge is there to catch drift with a high degree
of certainty, not to prove it absent. A low confidence is a sign for an
agent or a person to look again, and to find better wording for a test or
a spec.

Looking again settled all nine:

| Leaf | Confidence | What settled it |
| --- | --- | --- |
| check § 1.2 Unfinished leaves | 74% | A test with its spec inline, including an in-progress leaf, which no test had referenced |
| claim § 1.15 Conflicts between platforms | 65% | The maintainer found the sentence confusing. It was reworded, one case per clause |
| claim § 2.4 Releasing a platform | 79% | A release without `--platform` now gives up a whole-section claim and two platforms at once; before, it held one claim |
| fmt § 3.2 Key order | 77% | One block with every key, out of order. Before, three tests showed the order in pieces, and two keys never |
| judge § 4.5 Judgment version | 69% | The maintainer's suggestion: a digest of the request for each judgment version, in a test of its own |
| skill § 1.1 Output | 78% | The front matter is checked on the command's stdout itself |
| metadata § 4.1 Status values | 78% | Rewording. Near misses reached 79%, and adding a test of the parser alone fell to 72%. The clause bound the spec's author, so it was reworded as what check accepts |
| spec-files § 3.2 Heading lines | 74% | A test only about heading lines, at all six levels |
| lsp § 1.7 Any input | 77% | A test that sends malformed requests and counts one answer to each |

judge § 4.5 says that specrail must raise its judgment version whenever it
changes what the judge is shown. That is a rule for whoever changes
specrail, which no test can follow them around to enforce. The maintainer
suggested hashing the test data and pinning the hash against the version.
Every judgment version now has the SHA-256 digest of the request judge
sends about a fixed project. A test fails until a changed request has a
digest of its own, and there must be as many digests as versions. In the
long test that pins the request, this rose to 76%. In a test of its own,
it passed.

While adding check § 1.2's test, the new test went between the two
reference lines of the test below it. That left check § 1.1's claim on a
test that does not check it, the same slip as commit `1cb34bf`. The judge
caught it at 75% on the next run, and the claim went back.

## What it showed

- **Coverage counting cannot tell where a reference points.** Three times
  a claim slid onto the wrong test, in two old commits and once during this
  work, and check counted the leaf as covered each time. The judge doubted
  every one.
- **A test checks what it plainly checks.** Most doubts were settled by
  making a test say what it checks: inputs written inline, an assertion
  made explicit, or a test of its own for a requirement that was checked
  in passing.
- **Doubts about tests find problems in specs.** Eight changes to specs
  came out of this work:
  - two drifts found in the first review;
  - three more found while writing tests;
  - judge.spec.md § 4.8 marked planned;
  - two sentences reworded because no test could settle them. claim § 1.15
    was hard to read. metadata § 4.1 bound the spec's author rather than
    the program, which reads as untestable.
- **The free tier is slow.** A full run of specrail's 356 subjects took
  27 minutes, nearly all of it spent within Gemini's free limit on input
  tokens a minute. Most requests took a second or less.

`record_doubts.py` writes `doubts.json` from the repository, its
`specrail.verdicts` and what `specrail check --json` reports, keeping the
reviews and resolutions of an earlier record:

```sh
python3 website/case-studies/self-judge/record_doubts.py . zig-out/bin/specrail \
  website/case-studies/self-judge
```

This directory is outside the website's sources, so the site does not build
it, and `specrail.toml` excludes `website/**`, so the reference lines that
the record quotes from tests are not read as references.
