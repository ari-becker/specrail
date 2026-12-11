// /llms.txt, the index of the docs for agents (https://llmstxt.org): what
// specrail is, then every docs page, in sidebar order, linked to its
// Markdown copy.
import type { APIRoute } from 'astro';
import { agentDocs } from '../lib/agent-docs';
import { markdownPath } from '../lib/agent-markdown';
import { GITHUB_URL } from '../lib/site';

export const GET: APIRoute = async ({ site }) => {
	const url = (path: string) => new URL(path, site).href;
	const groups = await agentDocs();
	const lines = [
		'# specrail',
		'',
		'> specrail keeps natural-language specs linked to the tests that prove them. `specrail check` fails until every finished requirement is claimed by a test: a signal coding agents can work against, and humans can trust.',
		'',
		'Requirements live in numbered sections of Markdown files under `specs/`. A test names the requirement it verifies in a one-line comment, `specrail: verifies <path> § <number> <title>`. specrail is a single command-line binary that needs only git.',
		'',
		`Every page below is Markdown. The same pages, as HTML, are at the same paths without \`.md\`. The source is at ${GITHUB_URL}.`,
	];
	for (const group of groups) {
		lines.push('', `## ${group.label}`, '');
		for (const page of group.pages) {
			lines.push(`- [${page.label}](${url(markdownPath(page.slug))})${page.description ? `: ${page.description}` : ''}`);
		}
	}
	lines.push('', '## Optional', '', `- [All of the docs in one file](${url('/llms-full.txt')})`);
	return new Response(`${lines.join('\n')}\n`, { headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
};
