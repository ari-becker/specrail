// Tiny helpers for the hand-highlighted panels on the landing page.

export function esc(text: string): string {
	return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

/** Wraps escaped text in a token span: `t('kw', 'MUST')`. */
export function t(kind: string, text: string): string {
	return `<span class="t-${kind}">${esc(text)}</span>`;
}

/** A whole line, marked for emphasis. */
export function mark(html: string): string {
	return `<span class="t-mark">${html}</span>`;
}

/** A shell command line with its prompt. */
export function cmd(text: string): string {
	return `${t('prompt', '$')} ${t('cmd', text)}`;
}

/** A diagnostic line, colored as `specrail check --color=always` colors it. */
export function diag(location: string, severity: 'error' | 'warning' | 'note', message: string): string {
	return `${t('loc', location)} ${t(severity, severity)}: ${esc(message)}`;
}

/** Highlights uppercase RFC 2119 keywords in a line of prose. */
export function prose(text: string): string {
	return esc(text).replace(
		/\b(MUST NOT|MUST|SHOULD NOT|SHOULD|MAY|REQUIRED|OPTIONAL)\b/g,
		'<span class="t-kw">$1</span>',
	);
}

/** A spec heading: `### § 1.1.2 Accept password login`. */
export function heading(hashes: string, number: string, title: string): string {
	return `${t('hash', hashes)} ${t('sec', `§ ${number}`)} ${t('title', title)}`;
}
