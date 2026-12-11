"""Records every requirement that specrail's judge doubts in specrail's own
specs, with what the judge was shown, for a case study.

Usage: record_doubts.py <repository root> <specrail binary> <output directory>
"""
import datetime, json, os, re, subprocess, sys

root, binary, out_dir = sys.argv[1:4]
os.makedirs(out_dir, exist_ok=True)

check = subprocess.run([binary, "check", "--json"], cwd=root, capture_output=True, text=True)
report = json.loads(check.stdout)
summary = report["summary"]

doubt_re = re.compile(
    r"'(?P<word>\w+)' is in doubt(?: on (?P<platform>\S+))?: the judge is (?P<pct>\d+)% sure")
heading_re = re.compile(r"^(#+) § (\S+) (.*)$")


def read_lines(path):
    with open(os.path.join(root, path), encoding="utf-8") as f:
        return f.read().split("\n")


def leaf_at(lines, line):
    """The heading at or above the 1-based `line`, and the leaf's text."""
    i = line - 1
    while i >= 0 and not heading_re.match(lines[i]):
        i -= 1
    m = heading_re.match(lines[i])
    j = i + 1
    while j < len(lines) and not heading_re.match(lines[j]):
        j += 1
    return m.group(2), m.group(3), "\n".join(lines[i:j]).strip()


MARKER = "specrail:"
PREFIX_CHARS = " \t/*#-;%!<({"
CLOSERS = ("*/", "-->", "*)", "-}")


def scan_line(raw):
    """The kind of reference line `raw` is, as specrail's scanner reads it:
    "reference", "citation", or None for a line that names no section."""
    line = raw.rstrip("\r")
    idx = line.find(MARKER)
    if idx < 0 or any(c not in PREFIX_CHARS for c in line[:idx]):
        return None
    rest = line[idx + len(MARKER):].rstrip(" \t")
    for closer in CLOSERS:
        if rest.endswith(closer):
            rest = rest[:-len(closer)].rstrip(" \t")
            break
    if not rest or rest[0] not in " \t":
        return "reference"
    word = rest.lstrip(" \t").split(None, 1)[0] if rest.strip() else ""
    return "citation" if word == "see" else "reference"


def is_blank(line):
    return not line.strip(" \t")


def indentation(line):
    return len(line) - len(line.lstrip(" \t"))


def closes(line):
    t = line[indentation(line):]
    if not t:
        return False
    if t[0] in "})]":
        return True
    return t.startswith("end") and (len(t) == 3 or not (t[3].isalnum() or t[3] == "_"))


def test_end(lines, first):
    base = indentation(lines[first])
    deeper = False
    end = first + 1
    i = first + 1
    while i < len(lines):
        l = lines[i]
        if scan_line(l) == "reference":
            break
        if is_blank(l):
            starts = i + 1 < len(lines) and not is_blank(lines[i + 1]) and \
                indentation(lines[i + 1]) <= base
            if starts and not deeper:
                break
            i += 1
            continue
        depth = indentation(l)
        if depth < base:
            break
        if depth == base and deeper:
            if closes(l):
                end = i + 1
            break
        if depth > base:
            deeper = True
        end = i + 1
        i += 1
    return end


def test_after(lines, last):
    """The lines of the test below the reference group ending at the
    0-based `last`, as judge.spec.md § 3 has the judge find them."""
    first = last + 1
    while first < len(lines) and is_blank(lines[first]):
        first += 1
    if first == len(lines):
        return first + 1, []
    end = test_end(lines, first)
    return first + 1, [l for l in lines[first:end] if scan_line(l) is None]


def source_lines(path):
    with open(os.path.join(root, path), encoding="utf-8", newline="") as f:
        text = f.read()
    lines = [l.rstrip("\r") for l in text.split("\n")]
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def tests_of(spec, number, title):
    """Every test whose reference group names the leaf, in order of path
    and line. For a cell, the judge is shown only those of them that cover
    its platform, which this does not sort out: none of specrail's doubts
    was of a cell."""
    needle = f"specrail: verifies {spec} § {number} {title}"
    found = subprocess.run(["git", "grep", "-n", "-F", needle], cwd=root,
                           capture_output=True, text=True).stdout.splitlines()
    groups = set()
    for hit in found:
        path, n, _ = hit.split(":", 2)
        if path.startswith("website/") or path.endswith(".md"):
            continue
        lines = source_lines(path)
        last = int(n) - 1
        if scan_line(lines[last]) != "reference":
            continue
        while last + 1 < len(lines) and scan_line(lines[last + 1]) == "reference":
            last += 1
        groups.add((path, last))
    tests = []
    for path, last in sorted(groups):
        first, code = test_after(source_lines(path), last)
        if code:
            tests.append({"path": path, "line": first, "code": "\n".join(code)})
    return tests


# What a review found of each doubt, kept from an earlier record of it.
reviewed = {}
earlier = os.path.join(out_dir, "doubts.json")
if os.path.exists(earlier):
    with open(earlier, encoding="utf-8") as f:
        for d in json.load(f)["doubts"]:
            reviewed[(d["spec"], d["section"], d["line"], d["column"], d["platform"])] = d

doubts = []
for d in report["diagnostics"]:
    m = doubt_re.search(d["message"])
    if d["severity"] != "error" or not m:
        continue
    lines = read_lines(d["path"])
    number, title, leaf = leaf_at(lines, d["line"])
    line_text = lines[d["line"] - 1]
    col = d["column"] - 1
    word = m.group("word")
    doubts.append({
        "spec": d["path"],
        "section": number,
        "title": title,
        "line": d["line"],
        "column": d["column"],
        "keyword": word,
        "platform": m.group("platform"),
        "confidence": int(m.group("pct")),
        "classification": None,
        "remedy": None,
        "note": None,
        "resolution": None,
        "marked_line": line_text[:col] + "[[" + word + "]]" + line_text[col + len(word):],
        "leaf": leaf,
        "tests": tests_of(d["path"], number, title),
    })
    was = reviewed.get((d["path"], number, d["line"], d["column"], m.group("platform")))
    if was:
        for k in ("classification", "remedy", "note", "resolution"):
            doubts[-1][k] = was.get(k)

head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True,
                      text=True).stdout.strip()
record = {
    "what": "Every requirement of specrail's own specs that specrail's judge doubted, "
            "on its first run over them, with the tests it was shown.",
    "recorded": datetime.date.today().isoformat(),
    "parent_commit": head,
    "provider": "gemini",
    "model": "gemini-decision-1",
    "min_confidence": 80,
    "subjects": summary.get("subjects"),
    "judged_subjects": summary.get("judged_subjects"),
    "doubted_subjects": summary.get("doubted_subjects"),
    "doubted_requirements": len(doubts),
    "doubts": doubts,
}
with open(os.path.join(out_dir, "doubts.json"), "w", encoding="utf-8") as f:
    json.dump(record, f, indent=2, ensure_ascii=False)
    f.write("\n")
print(f"{len(doubts)} doubted requirements in {summary.get('doubted_subjects')} of "
      f"{summary.get('judged_subjects')}/{summary.get('subjects')} judged subjects; "
      f"{sum(1 for d in doubts if not d['tests'])} with no test found")
