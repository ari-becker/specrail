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

`doubts.json` holds each of them:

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
  reviewed, and what would settle it.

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

`record_doubts.py` writes `doubts.json` from the repository, its
`specrail.verdicts` and what `specrail check --json` reports:

```sh
python3 website/case-studies/self-judge/record_doubts.py . zig-out/bin/specrail \
  website/case-studies/self-judge
```

This directory is outside the website's sources, so the site does not build
it, and `specrail.toml` excludes `website/**`, so the reference lines that
the record quotes from tests are not read as references.
