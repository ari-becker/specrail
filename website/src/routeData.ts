// Starlight route middleware: each docs page links to its Markdown copy, so
// an agent that lands on the HTML can find the Markdown.
import { defineRouteMiddleware } from '@astrojs/starlight/route-data';
import { markdownPath } from './lib/agent-markdown';

export const onRequest = defineRouteMiddleware((context) => {
	const { entry, head } = context.locals.starlightRoute;
	// Starlight's own pages, such as the 404, have no Markdown copy
	if (!entry.id.startsWith('docs')) return;
	head.push({
		tag: 'link',
		attrs: { rel: 'alternate', type: 'text/markdown', href: markdownPath(entry.id), title: 'This page as Markdown' },
	});
});
