#!/bin/sh
# Renders the Markdown documents in src/markdown/anchors/ on GitHub and on
# GitLab, and records the anchor that each host gives each heading it renders,
# as <name>.github.json and <name>.gitlab.json beside <name>.md. The Markdown
# flavors' tests compare the anchors specrail makes with these, so run this
# again when a host may have changed how it makes them, and when a document
# changes.
#
#   tools/anchor-corpus.sh [<name>...]
#
# A file holds one document, or several separated by lines that read
# `+++ next document +++`, each rendered on its own. A record is a list with
# an entry for each document: a list with an entry for each heading the host
# rendered, in order, which is the heading's anchor, or null when the host
# gave it none.
#
# It needs `gh` logged in to github.com and `glab` logged in to gitlab.com,
# since GitLab renders Markdown only for a signed-in user. Nothing is stored
# on either host: both only render the text they are sent.

set -eu

cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [ $# -eq 0 ]; then
    set -- $(cd src/markdown/anchors && ls ./*.md | sed 's|^\./||; s|\.md$||')
fi

for name in "$@"; do
    python3 -I - "src/markdown/anchors/$name.md" "$tmp" <<'EOF'
import json, subprocess, sys
from html.parser import HTMLParser

doc_path, tmp = sys.argv[1], sys.argv[2]
text = open(doc_path, encoding="utf-8", errors="surrogateescape").read()
docs = text.split("\n+++ next document +++\n")


class Headings(HTMLParser):
    """Each heading, in order, with the href of the anchor link given it."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.found = []

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self.found.append(None)
        elif tag == "a" and "anchor" in (a.get("class") or "").split():
            href = a.get("href") or ""
            if self.found and self.found[-1] is None and href.startswith("#"):
                self.found[-1] = href[1:]


def headings(page):
    p = Headings()
    p.feed(page)
    p.close()
    return p.found


def github(doc):
    path = f"{tmp}/doc.md"
    open(path, "w", encoding="utf-8", errors="surrogateescape").write(doc)
    cmd = ["gh", "api", "markdown", "-f", "mode=markdown", "-F", f"text=@{path}"]
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout


def gitlab(doc):
    path = f"{tmp}/body.json"
    json.dump({"text": doc, "gfm": True}, open(path, "w"))
    cmd = ["glab", "api", "markdown", "-X", "POST", "-H",
           "Content-Type: application/json", "--input", path]
    out = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
    return json.loads(out)["html"]


for host, render in (("github", github), ("gitlab", gitlab)):
    record = [headings(render(d)) for d in docs]
    out = doc_path[: -len(".md")] + f".{host}.json"
    with open(out, "w", encoding="utf-8") as f:
        json.dump(record, f, ensure_ascii=False, indent=1)
        f.write("\n")
    counts = ", ".join(str(len(r)) for r in record)
    print(f"{doc_path} on {host}: {counts}")
EOF
done
