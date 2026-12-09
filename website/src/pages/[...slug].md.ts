// Each docs page as Markdown, for agents: /docs.md, /docs/quick-start.md and
// so on, beside the HTML pages, written at build time.
import type { APIRoute, GetStaticPaths, InferGetStaticPropsType } from 'astro';
import { getCollection } from 'astro:content';
import { pageMarkdown } from '../lib/agent-markdown';

export const getStaticPaths = (async () => {
	const docs = await getCollection('docs');
	return docs.map((entry) => ({
		params: { slug: entry.id },
		props: { page: { id: entry.id, title: entry.data.title, description: entry.data.description, body: entry.body ?? '' } },
	}));
}) satisfies GetStaticPaths;

type Props = InferGetStaticPropsType<typeof getStaticPaths>;

// Under the title, where to find every other page
export const GET: APIRoute<Props> = ({ props, site }) => {
	const markdown = pageMarkdown(props.page);
	const index = `> The index of these docs, for agents: ${new URL('/llms.txt', site).href}`;
	const title = markdown.indexOf('\n\n');
	const text = `${markdown.slice(0, title)}\n\n${index}${markdown.slice(title)}`;
	return new Response(text, { headers: { 'Content-Type': 'text/markdown; charset=utf-8' } });
};
