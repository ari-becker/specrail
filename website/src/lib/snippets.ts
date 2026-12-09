// Code blocks that the docs fill in with the current version. The MDX pages
// show them with <Code code={name} />, and the Markdown copies for agents
// (lib/agent-markdown.ts) fill them in by the same name.
import { VERSION } from './site';

export const dockerfile = `FROM debian:trixie-slim
ARG SPECRAIL_VERSION=${VERSION}
ADD https://raw.githubusercontent.com/ari-becker/specrail/v\${SPECRAIL_VERSION}/install.sh /tmp/install-specrail.sh
RUN sh /tmp/install-specrail.sh "$SPECRAIL_VERSION" \\
 && rm -rf /tmp/install-specrail.sh /var/lib/apt/lists/*`;

export const debianWorkflow = `name: Specs

on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read

jobs:
  specrail:
    runs-on: ubuntu-latest
    container: debian:trixie-slim
    env:
      SPECRAIL_VERSION: ${VERSION}
    steps:
      - name: Install specrail
        run: |
          apt-get update -q
          apt-get install -y -q --no-install-recommends ca-certificates curl
          curl -fsSL -o /tmp/install-specrail.sh \\
            "https://raw.githubusercontent.com/ari-becker/specrail/v\${SPECRAIL_VERSION}/install.sh"
          sh /tmp/install-specrail.sh "$SPECRAIL_VERSION"
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
      # The container runs as root, and the workspace belongs to the runner's
      # user, so git needs to be told the work tree is safe.
      - run: git config --global --add safe.directory "$GITHUB_WORKSPACE"
      - run: specrail check
      - run: specrail fmt --check`;

/** Each snippet, by the name the pages give it. */
export const snippets: Record<string, string> = { dockerfile, debianWorkflow };
