// The docs as plain Markdown, for agents. Each page's MDX source is rewritten
// line by line: imports go; the Starlight components the docs use become
// the Markdown they stand for; asides become block quotes; links to docs
// pages point at their Markdown copies; {VERSION} in prose becomes the
// version. A component or an expression this file does not know fails the
// build, so a new one cannot reach agents as raw MDX.
import { VERSION } from './site';
import { snippets } from './snippets';

type Page = { id: string; title: string; description?: string; body: string };

/** The path of a docs page's Markdown copy: `docs` → `/docs.md`, `docs/quick-start` → `/docs/quick-start.md`. */
export const markdownPath = (id: string) => `/${id}.md`;

/** A link to a docs page, `/docs/guides/ci/#anchor`, as a link to its Markdown copy. */
const toMarkdownLink = (href: string) => {
	const m = href.match(/^\/(docs(?:\/[^#?]*?)?)\/?(#.*)?$/);
	return m ? `${markdownPath(m[1])}${m[2] ?? ''}` : href;
};

/** The attributes of a component tag: `title="Quick start" href="/docs/"`. */
const attributes = (tag: string) =>
	Object.fromEntries([...tag.matchAll(/(\w+)=(?:"([^"]*)"|\{(\w+)\})/g)].map((m) => [m[1], m[2] ?? m[3]]));

// Tags that only wrap Markdown, and go
const wrappers = /^<\/?(Steps|Tabs|CardGrid)(\s[^>]*)?>$|^<\/TabItem>$/;

const asideLabels: Record<string, string> = { note: 'Note', tip: 'Tip', caution: 'Caution', danger: 'Danger' };

// The expressions the docs may write in prose, which the pages import from
// lib/site.ts, and the text each stands for
const expressions: Record<string, string> = { VERSION };

export function toMarkdown(id: string, body: string): string {
	const lines = body.replace(/\r\n/g, '\n').split('\n');
	const out: string[] = [];
	let fence = ''; // the marker of the code block the line is in, if any
	let quote = false; // inside an aside
	let tree = false; // inside a file tree
	const push = (line: string) => out.push(quote ? (line === '' ? '>' : `> ${line}`) : line);
	const fail = (i: number, why: string): never => {
		throw new Error(`${id}.mdx, line ${i + 1} after the frontmatter: ${why}, which the Markdown copy for agents cannot show: ${lines[i]}`);
	};

	for (let i = 0; i < lines.length; i++) {
		const line = lines[i];
		const trimmed = line.trim();

		// Code blocks pass through as they are
		if (fence) {
			push(line);
			if (trimmed === fence) fence = '';
			continue;
		}
		const opens = trimmed.match(/^(`{3,}|~{3,})/);
		if (opens) {
			fence = opens[1];
			push(line);
			continue;
		}

		if (/^import\s.+\sfrom\s/.test(trimmed)) continue;

		// A file tree, as a text block: each name at its depth, and its comment after #
		if (trimmed === '<FileTree>' || trimmed === '</FileTree>') {
			tree = trimmed === '<FileTree>';
			push(tree ? '```text' : '```');
			continue;
		}
		if (tree) {
			if (trimmed === '') continue;
			const item = line.match(/^(\s*)- (\S+)(?:\s+(.*))?$/) ?? fail(i, 'a file tree line that is not a list item');
			push(`${item[1]}${item[2]}${item[3] ? `  # ${item[3]}` : ''}`);
			continue;
		}
		if (wrappers.test(trimmed)) continue;

		// A tab's label, over its content
		const tab = trimmed.match(/^<TabItem\s[^>]*>$/);
		if (tab) {
			push(`**${attributes(trimmed).label ?? fail(i, 'a tab with no label')}**`);
			continue;
		}

		// A link card, which may run over several lines
		if (trimmed.startsWith('<LinkCard')) {
			let tag = trimmed;
			while (!tag.endsWith('/>')) {
				if (++i >= lines.length) fail(i - 1, 'an unclosed LinkCard');
				tag += ` ${lines[i].trim()}`;
			}
			const { title, description, href } = attributes(tag);
			if (!title || !href) fail(i, 'a LinkCard with no title or href');
			push(`- [${title}](${toMarkdownLink(href)})${description ? `: ${description}` : ''}`);
			continue;
		}

		// A code block filled in with the current version
		if (trimmed.startsWith('<Code ')) {
			const { code, lang, title } = attributes(trimmed);
			const text = snippets[code] ?? fail(i, `a Code block of an unknown snippet, ${code}`);
			push(`\`\`\`${lang ?? ''}${title ? ` title="${title}"` : ''}`);
			for (const l of text.split('\n')) push(l);
			push('```');
			continue;
		}

		// Asides: :::note, :::caution[Title], ... :::
		const aside = trimmed.match(/^:::(\w+)(?:\[(.*)\])?$/);
		if (aside) {
			const label = asideLabels[aside[1]] ?? fail(i, `an aside of an unknown kind, ${aside[1]}`);
			quote = true;
			push(`**${aside[2] ? `${label}: ${aside[2]}` : label}**`);
			push('');
			continue;
		}
		if (trimmed === ':::') {
			if (!quote) fail(i, 'an aside closed that was never opened');
			quote = false;
			continue;
		}

		if (/^export\s/.test(trimmed)) fail(i, 'an export');
		if (/<\/?[A-Z]\w*[\s/>]/.test(line.replace(/`[^`]*`/g, ''))) fail(i, 'a component');

		// Expressions, filled in, outside code spans, where braces are text
		const filled = line
			.split(/(`[^`]*`)/)
			.map((part, k) =>
				k % 2 === 1
					? part
					: part.replace(/(?<!\\)\{([^{}]*)\}/g, (_, name: string) => expressions[name.trim()] ?? fail(i, `an expression, {${name}}`)),
			)
			.join('');

		// Links to docs pages, to their Markdown copies
		push(filled.replace(/\]\((\/docs[^)\s]*)\)/g, (_, href: string) => `](${toMarkdownLink(href)})`));
	}
	if (fence) throw new Error(`${id}.mdx: a code block that never closes`);
	if (quote) throw new Error(`${id}.mdx: an aside that never closes`);
	if (tree) throw new Error(`${id}.mdx: a file tree that never closes`);

	// At most one blank line in a row, where wrappers went
	return out.join('\n').replace(/\n{3,}/g, '\n\n').trim();
}

/** A docs page as one Markdown document: its title, its description, then its content. */
export function pageMarkdown(page: Page): string {
	const parts = [`# ${page.title}`];
	if (page.description) parts.push(`> ${page.description}`);
	parts.push(toMarkdown(page.id, page.body));
	return `${parts.join('\n\n')}\n`;
}
