// /llms-full.txt: every docs page as Markdown, in sidebar order, in one file,
// for an agent that would rather read everything at once.
import type { APIRoute } from 'astro';
import { agentDocs } from '../lib/agent-docs';

export const GET: APIRoute = async () => {
	const pages = (await agentDocs()).flatMap((group) => group.pages);
	const text = pages.map((page) => page.markdown.trim()).join('\n\n---\n\n');
	return new Response(`${text}\n`, { headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
};
