// Pinned scroll stages (ScrollyGuardrail, for § 1 and § 2). The step whose
// stretch of the track crosses a line a third of the way down the viewport is
// the current one, and each stage keeps to its own steps. Every part of a
// figure that comes and goes carries the step it appears at (data-from), the
// last step it shows at (data-to) and any steps between that it sits out
// (data-except), and is marked before, shown or after.
// Each change of step is sent to the figure as a `scrolly:step` event, for
// parts that follow the steps on their own, such as ScrollyFiles.

for (const section of document.querySelectorAll<HTMLElement>('.scrolly')) {
	const figure = section.querySelector<HTMLElement>('.scrolly-figure');
	const spacers = [...section.querySelectorAll<HTMLElement>('.scrolly-spacer')];
	const captions = [...section.querySelectorAll<HTMLElement>('.scrolly-caption')];
	const marks = [...section.querySelectorAll<HTMLElement>('.scrolly-progress a')];
	if (!figure || spacers.length === 0) continue;
	const parts = [...figure.querySelectorAll<SVGElement | HTMLElement>('[data-from]')].filter(
		(el) => !el.closest('.files'),
	);
	// The stage's first step; its caption shows even while the figure waits before it
	const first = Number(section.dataset.first) || 1;

	const show = (n: number) => {
		const changed = figure.dataset.step !== String(n);
		figure.dataset.step = String(n);
		for (const part of parts) {
			const from = Number(part.dataset.from);
			const to = Number(part.dataset.to);
			const out = (part.dataset.except ?? '').split(' ').includes(String(n));
			part.classList.toggle('is-before', n < from);
			part.classList.toggle('is-shown', n >= from && n <= to && !out);
			part.classList.toggle('is-after', n > to);
		}
		const step = Math.max(n, first);
		for (const caption of captions) caption.classList.toggle('is-current', Number(caption.dataset.step) === step);
		for (const mark of marks) {
			const k = Number(mark.dataset.step);
			mark.classList.toggle('is-current', k === step);
			mark.classList.toggle('is-past', k < step);
			if (k === step) mark.setAttribute('aria-current', 'step');
			else mark.removeAttribute('aria-current');
		}
		if (changed) figure.dispatchEvent(new CustomEvent('scrolly:step', { detail: n }));
	};

	const observer = new IntersectionObserver(
		(entries) => {
			for (const entry of entries) {
				if (entry.isIntersecting) show(Number((entry.target as HTMLElement).dataset.step));
			}
		},
		{ rootMargin: '-35% 0px -65% 0px' },
	);
	spacers.forEach((spacer) => observer.observe(spacer));
	show(Number(figure.dataset.step) || first);
}
