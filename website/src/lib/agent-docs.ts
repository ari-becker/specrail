// The docs pages in sidebar order, with their Markdown, for llms.txt and
// llms-full.txt.
import { getCollection } from 'astro:content';
import { sidebar } from './sidebar.mjs';
import { pageMarkdown } from './agent-markdown';

export type AgentPage = { slug: string; label: string; description?: string; markdown: string };
export type AgentGroup = { label: string; pages: AgentPage[] };

export async function agentDocs(): Promise<AgentGroup[]> {
	const entries = new Map((await getCollection('docs')).map((entry) => [entry.id, entry]));
	const listed = new Set<string>();
	const groups = sidebar.map((group: { label: string; items: { label: string; slug: string }[] }) => ({
		label: group.label,
		pages: group.items.map(({ label, slug }) => {
			const entry = entries.get(slug);
			if (!entry) throw new Error(`The sidebar lists ${slug}, which is not a docs page`);
			listed.add(slug);
			const { title, description } = entry.data;
			return {
				slug,
				label,
				description,
				markdown: pageMarkdown({ id: slug, title, description, body: entry.body ?? '' }),
			};
		}),
	}));
	// A page left out of the sidebar would be left out of llms.txt too
	const unlisted = [...entries.keys()].filter((id) => !listed.has(id));
	if (unlisted.length > 0) throw new Error(`Docs pages missing from the sidebar: ${unlisted.join(', ')}`);
	return groups;
}
