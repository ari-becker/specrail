// Readies a docs page for paper while it prints, and puts it back after.
//
// The page prints in the light theme, the whiteprint, whichever theme is on
// screen, so that a printer spends its ink on the text and not on the
// blueprint sheet. starlight.css keeps the dark theme off paper, but the
// code blocks take their colors from the theme, which CSS alone cannot
// switch for print.
//
// Every tab's panel prints, rather than only the one selected: each panel
// carries its tab's label, which starlight.css letters above it on paper.

const root = document.documentElement;

for (const panel of document.querySelectorAll<HTMLElement>('starlight-tabs > [role="tabpanel"]')) {
	const tab = document.getElementById(panel.getAttribute('aria-labelledby') ?? '');
	const label = tab?.textContent?.trim();
	if (label) panel.dataset.printLabel = label;
}

let screenTheme: string | undefined;
addEventListener('beforeprint', () => {
	screenTheme = root.dataset.theme;
	root.dataset.theme = 'light';
});
addEventListener('afterprint', () => {
	if (screenTheme) root.dataset.theme = screenTheme;
});
