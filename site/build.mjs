// Сборка документации: node site/build.mjs [каталог]. Русские тексты лежат в content/*.md, английские
// в en/content/*.md, меню в nav.json и en/nav.json. Русский сайт в корне каталога, английский в en/.
// Ничего ставить не нужно, хватает Node.js 18 и новее. Готовые страницы открываются и без веб-сервера.
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
const outRoot = path.resolve(process.argv[2] || path.join(here, 'dist'));
const read = (f) => fs.readFileSync(path.resolve(here, f), 'utf8').replace(/\r\n/g, '\n');
const version = /^LBX_VERSION="([^"]+)"/m.exec(read('../lib/core.sh'))[1];

// английскую luckybx собирает tools/lang.py, из неё берётся английский список команд
if (!fs.existsSync(path.join(root, 'lang/en/luckybx'))) {
	for (const py of ['python3', 'python']) {
		try { execFileSync(py, ['-X', 'utf8', 'tools/lang.py', 'build'], { cwd: root, stdio: 'ignore' }); break; } catch { /* следующий */ }
	}
}

const LANGS = [
	{
		code: 'ru', dir: '', nav: 'nav.json', content: 'content', img: 'img', luckybx: '../luckybx', other: 'en', otherName: 'English',
		t: {
			copy: 'Копировать', copied: 'Готово', why: 'Почему так', anchor: 'Ссылка на раздел', sections: 'Разделы', search: 'Поиск',
			theme: 'Светлая или тёмная тема', find: 'Что найти', findLabel: 'Поиск по документации', close: 'Закрыть', version: 'Версия',
			prev: 'Назад', next: 'Дальше', onPage: 'На этой странице', install: 'Установка', quick: 'Быстрый старт', none: 'Ничего не нашлось',
		},
	},
	{
		code: 'en', dir: 'en', nav: 'en/nav.json', content: 'en/content', img: 'en/img', luckybx: '../lang/en/luckybx', other: 'ru', otherName: 'Русский',
		t: {
			copy: 'Copy', copied: 'Copied', why: 'Why', anchor: 'Link to this section', sections: 'Sections', search: 'Search',
			theme: 'Light or dark theme', find: 'What to find', findLabel: 'Search the documentation', close: 'Close', version: 'Version',
			prev: 'Back', next: 'Next', onPage: 'On this page', install: 'Installation', quick: 'Quick start', none: 'Nothing found',
		},
	},
];

// размер PNG из заголовка, чтобы страница не прыгала при загрузке (снимки сняты в двойном масштабе)
const pngSize = (f) => { try { const b = fs.readFileSync(f); return [b.readUInt32BE(16) / 2, b.readUInt32BE(20) / 2]; } catch { return [0, 0]; } };
const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const plain = (s) => s.replace(/\[\?\]\(# "([^"]+)"\)/g, ' $1').replace(/`|\*\*/g, '').replace(/\[([^\]]+)\]\([^)]+\)/g, '$1');
const errors = [];
const sun = '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
const logo = '<svg class="logo" viewBox="0 0 32 32" aria-hidden="true"><rect width="32" height="32" rx="8"/><path d="M10 8v16h12"/><circle cx="20.5" cy="11.5" r="3.5"/></svg>';
const names = {};

function build(L) {
	const nav = JSON.parse(read(L.nav));
	const t = L.t;
	const err = (s) => errors.push(`${L.code}: ${s}`);
	const out = path.join(outRoot, L.dir);
	const up = L.dir ? '../' : '';
	// ссылка на ту же страницу на другом языке
	const alt = (file) => (L.dir ? `../${file}` : `${L.other}/${file}`);
	// список команд берётся из самой luckybx, поэтому не расходится с ней
	const usage = /usage\(\) \{\n\tcat <<EOF\n([\s\S]*?)\nEOF/.exec(read(L.luckybx))[1].replace('$LBX_VERSION', version);

	function inline(s) {
		const keep = [];
		// вопросик с пояснением: [?](# "текст")
		s = s.replace(/\[\?\]\(# "([^"]+)"\)/g, (_, x) => `\u0000${keep.push(`<button type="button" class="why" aria-label="${t.why}: ${esc(x)}" data-why="${esc(x)}">?</button>`) - 1}\u0000`);
		s = s.replace(/`([^`]+)`/g, (_, c) => `\u0000${keep.push(`<code>${esc(c)}</code>`) - 1}\u0000`);
		s = esc(s)
			.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (_, x, u) => `<a href="${u.replace(/^([a-z0-9-]+)\.md/, '$1.html')}">${x}</a>`)
			.replace(/\*\*([^*]+)\*\*/g, '<b>$1</b>');
		return s.replace(/\u0000(\d+)\u0000/g, (_, i) => keep[i]);
	}

	function markdown(src, page) {
		const lines = src.split('\n');
		const toc = [];
		const sections = [];
		const ids = new Set();
		let html = '';
		let i = 0;
		const text = (s) => { if (!sections.length) sections.push({ id: '', title: '', text: '' }); sections.at(-1).text += plain(s) + ' '; };
		while (i < lines.length) {
			const l = lines[i];
			if (!l.trim()) { i++; continue; }
			let m;
			if ((m = /^```(\w*)/.exec(l))) {
				const code = [];
				for (i++; i < lines.length && !lines[i].startsWith('```'); i++) code.push(lines[i]);
				i++;
				const body = code.join('\n') === '{{commands}}' ? usage.split('\n').slice(2).join('\n') : code.join('\n');
				text(body);
				html += `<div class="code"><button type="button" class="copy">${t.copy}</button><pre><code>${esc(body)}</code></pre></div>\n`;
			} else if ((m = /^(##+) (.+)$/.exec(l))) {
				const level = m[1].length;
				let id = plain(m[2]).toLowerCase().replace(/[^a-zа-яё0-9]+/g, '-').replace(/^-|-$/g, '');
				while (ids.has(id)) id += '-2';
				ids.add(id);
				if (level === 2) toc.push([id, plain(m[2])]);
				sections.push({ id, title: plain(m[2]), text: '' });
				html += `<h${level} id="${id}">${inline(m[2])}<a class="anchor" href="#${id}" aria-label="${t.anchor}">#</a></h${level}>\n`;
				i++;
			} else if ((m = /^!\[([^\]]*)\]\(img\/([\w.-]+\.png)\)$/.exec(l))) {
				// снимок экрана: ![подпись](img/файл.png), картинки у каждого языка свои
				const f = path.join(here, L.img, m[2]);
				if (!fs.existsSync(f)) err(`${page}: нет картинки ${L.img}/${m[2]}`);
				const [w, h] = pngSize(f);
				text(m[1]);
				html += `<figure class="shot"><img src="img/${m[2]}" alt="${esc(m[1])}" width="${w}" height="${h}" loading="lazy"><figcaption>${esc(m[1])}</figcaption></figure>\n`;
				i++;
			} else if ((m = /^> \[!(note|warn)\]/.exec(l))) {
				const body = [];
				for (i++; i < lines.length && lines[i].startsWith('>'); i++) body.push(lines[i].replace(/^> ?/, ''));
				text(body.join(' '));
				html += `<div class="call ${m[1]}"><p>${inline(body.join(' '))}</p></div>\n`;
			} else if (l.startsWith('|')) {
				const rows = [];
				for (; i < lines.length && lines[i].startsWith('|'); i++) rows.push(lines[i].replace(/^\||\|\s*$/g, '').split('|').map((c) => c.trim()));
				const head = rows.shift();
				if (rows.length && rows[0].every((c) => /^:?-+:?$/.test(c))) rows.shift();
				for (const r of rows) {
					if (r.length !== head.length) err(`${page}: в строке таблицы другое число столбцов: ${r.join(' | ')}`);
					text(r.join(' '));
				}
				const tr = (r, h) => `<tr>${r.map((c, n) => (h || !n ? `<th scope="${h ? 'col' : 'row'}">${inline(c)}</th>` : `<td>${inline(c)}</td>`)).join('')}</tr>`;
				html += `<div class="tbl"><table><thead>${tr(head, true)}</thead><tbody>${rows.map((r) => tr(r, false)).join('')}</tbody></table></div>\n`;
			} else if ((m = /^(\d+\.|-) /.exec(l))) {
				const tag = m[1] === '-' ? 'ul' : 'ol';
				const re = tag === 'ul' ? /^- (.*)$/ : /^\d+\. (.*)$/;
				const items = [];
				let k;
				while (i < lines.length && ((k = re.exec(lines[i])) || /^\s{2,}\S/.test(lines[i]))) {
					if (k) items.push(k[1]); else items[items.length - 1] += ' ' + lines[i].trim();
					i++;
				}
				items.forEach(text);
				html += `<${tag}>${items.map((x) => `<li>${inline(x)}</li>`).join('')}</${tag}>\n`;
			} else {
				const p = [];
				while (i < lines.length && lines[i].trim() && !/^(```|##|> |- |\||\d+\. |!\[)/.test(lines[i])) p.push(lines[i++]);
				if (!p.length) { err(`${page}: непонятная строка: ${l}`); i++; continue; }
				text(p.join(' '));
				html += `<p>${inline(p.join(' '))}</p>\n`;
			}
		}
		return { html, toc, sections, ids };
	}

	const pages = [];
	for (const g of nav.groups) {
		for (const name of g.pages) {
			const src = read(`${L.content}/${name}.md`);
			const m = /^# (.+)\n/.exec(src);
			if (!m) { err(`${name}: первая строка должна быть заголовком «# ...»`); continue; }
			pages.push({ name, group: g.title, title: m[1], ...markdown(src.slice(m[0].length), name) });
		}
	}
	for (const f of fs.readdirSync(path.join(here, L.content))) {
		const name = f.replace(/\.md$/, '');
		if (!pages.some((p) => p.name === name)) err(`${f}: нет в ${L.nav}`);
	}
	names[L.code] = pages.map((p) => p.name).join(' ');
	// ссылки между страницами и на разделы
	const all = new Map(pages.map((p) => [`${p.name}.html`, p]));
	for (const p of pages) {
		for (const [, u] of p.html.matchAll(/<a href="([^"]+)"/g)) {
			if (/^https?:/.test(u)) continue;
			const [file, hash] = decodeURI(u).split('#');
			const target = file ? all.get(file) : p;
			if (!target) err(`${p.name}: ссылка в никуда ${u}`);
			else if (hash && !target.ids.has(hash)) err(`${p.name}: нет раздела ${u}`);
		}
	}

	const tops = nav.top.map((name) => pages.find((p) => p.name === name));

	function shell({ title, desc, body, cur, file, cls = '' }) {
		const side = nav.groups.map((g) => `<div class="group">${esc(g.title)}</div>` + g.pages.map((n) => {
			const p = pages.find((x) => x.name === n);
			return p ? `<a href="${n}.html"${n === cur ? ' class="on" aria-current="page"' : ''}>${esc(p.title)}</a>` : '';
		}).join('')).join('');
		return `<!doctype html>
<html lang="${L.code}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${esc(title)}</title>
<meta name="description" content="${esc(desc)}">
<link rel="alternate" hreflang="${L.other}" href="${alt(file)}">
<link rel="icon" href="${up}favicon.svg" type="image/svg+xml">
<script>(function(){try{var t=localStorage.getItem('lbx-theme');if(t)document.documentElement.dataset.theme=t}catch(e){}})()</script>
<link rel="stylesheet" href="${up}style.css">
</head>
<body class="${cls}" data-copy="${t.copy}" data-copied="${t.copied}" data-none="${t.none}">
<header class="top">
<button type="button" class="burger" aria-label="${t.sections}" aria-expanded="false"><span></span></button>
<a class="brand" href="index.html">${logo}LuckyBX</a>
<nav class="topnav">${tops.map((p) => `<a href="${p.name}.html"${p.name === cur ? ' class="on"' : ''}>${esc(p.title)}</a>`).join('')}</nav>
<button type="button" class="find"><span>${t.search}</span><kbd>Ctrl K</kbd></button>
<a class="lang" href="${alt(file)}" hreflang="${L.other}" lang="${L.other}">${L.otherName}</a>
<button type="button" class="theme" aria-label="${t.theme}">${sun}</button>
</header>
<div class="shade"></div>
<aside class="side"><nav>${side}</nav><div class="ver">${t.version} ${version}</div></aside>
${body}
<dialog class="search"><form method="dialog"><input type="search" placeholder="${t.find}" autocomplete="off" aria-label="${t.findLabel}"><button aria-label="${t.close}">Esc</button></form><div class="hits"></div></dialog>
<script src="search.js" defer></script>
<script src="${up}app.js" defer></script>
</body>
</html>
`;
	}

	fs.mkdirSync(out, { recursive: true });
	pages.forEach((p, n) => {
		const prev = pages[n - 1];
		const next = pages[n + 1];
		const first = p.sections[0]?.text.trim() || p.title;
		const body = `<main class="page"><article>
<div class="crumb">${esc(p.group)}</div>
<h1>${inline(p.title)}</h1>
${p.html}
<div class="pn">${prev ? `<a href="${prev.name}.html"><small>${t.prev}</small>${esc(prev.title)}</a>` : '<span></span>'}${next ? `<a class="next" href="${next.name}.html"><small>${t.next}</small>${esc(next.title)}</a>` : ''}</div>
</article>
${p.toc.length > 1 ? `<nav class="toc"><div class="group">${t.onPage}</div>${p.toc.map(([id, x]) => `<a href="#${id}">${esc(x)}</a>`).join('')}</nav>` : '<div class="toc"></div>'}
</main>`;
		fs.writeFileSync(path.join(out, `${p.name}.html`), shell({ title: `${p.title} · LuckyBX`, desc: first.slice(0, 160), body, cur: p.name, file: `${p.name}.html` }));
	});

	const home = nav.home;
	fs.writeFileSync(path.join(out, 'index.html'), shell({
		title: 'LuckyBX', desc: home.text, cls: 'home', cur: '', file: 'index.html',
		body: `<main class="hero"><h1>${esc(home.title)}</h1><p class="lead">${esc(home.text)}</p>
<div class="btns"><a class="btn" href="install.html">${t.install}</a><a class="btn ghost" href="quickstart.html">${t.quick}</a></div>
<div class="code"><pre><code>${esc(home.menu.join('\n'))}</code></pre></div>
<div class="cards">${home.cards.map((c) => `<a class="card" href="${c.page}.html"><b>${esc(c.title)}</b><span>${esc(c.text)}</span></a>`).join('')}</div></main>`,
	}));
	for (const c of home.cards) if (!all.has(`${c.page}.html`)) err(`главная: нет страницы ${c.page}`);

	const idx = pages.flatMap((p) => p.sections.filter((s) => s.text.trim() || s.title)
		.map((s) => [p.name, s.id, p.title, s.title, s.text.replace(/\s+/g, ' ').trim()]));
	fs.writeFileSync(path.join(out, 'search.js'), `window.LBX_INDEX=${JSON.stringify(idx)};\n`);
	if (!L.dir) for (const f of ['style.css', 'app.js', 'favicon.svg']) fs.copyFileSync(path.join(here, f), path.join(out, f));
	const img = path.join(here, L.img);
	if (fs.existsSync(img)) {
		fs.mkdirSync(path.join(out, 'img'), { recursive: true });
		for (const f of fs.readdirSync(img)) if (f.endsWith('.png')) fs.copyFileSync(path.join(img, f), path.join(out, 'img', f));
	}
	return pages.length + 1;
}

const counts = LANGS.map(build);
// у обоих языков одни и те же страницы в одном порядке, иначе переключатель языка поведёт в никуда
if (names.ru !== names.en) errors.push(`страницы на русском и английском не совпадают:\n  ru: ${names.ru}\n  en: ${names.en}`);
if (errors.length) { console.error(errors.map((e) => `ОШИБКА: ${e}`).join('\n')); process.exit(1); }

// для публикации: LBX_SITE_URL=https://luckybx.luckyman.name node site/build.mjs каталог
// добавляет карту сайта, robots.txt и страницу 404 (на GitHub Pages она отдаётся по любому адресу, поэтому ссылки от корня)
const siteUrl = (process.env.LBX_SITE_URL || '').replace(/\/+$/, '');
if (siteUrl) {
	const day = new Date().toISOString().slice(0, 10);
	const urls = LANGS.flatMap((L) => ['', ...names[L.code].split(' ').map((n) => `${n}.html`)].map((f) => `${siteUrl}/${L.dir ? `${L.dir}/` : ''}${f}`));
	fs.writeFileSync(path.join(outRoot, 'sitemap.xml'), `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls.map((u) => `  <url><loc>${u}</loc><lastmod>${day}</lastmod></url>`).join('\n')}\n</urlset>\n`);
	fs.writeFileSync(path.join(outRoot, 'robots.txt'), `User-agent: *\nAllow: /\n\nSitemap: ${siteUrl}/sitemap.xml\n`);
	fs.writeFileSync(path.join(outRoot, '404.html'), `<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>404 · LuckyBX</title>
<meta name="robots" content="noindex">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<script>(function(){try{var t=localStorage.getItem('lbx-theme');if(t)document.documentElement.dataset.theme=t}catch(e){}})()</script>
<link rel="stylesheet" href="/style.css">
</head>
<body class="home">
<main class="hero"><h1>404</h1>
<p class="lead">Такой страницы нет. <span lang="en">This page does not exist.</span></p>
<div class="btns"><a class="btn" href="/">Документация</a><a class="btn ghost" href="/en/" lang="en">Documentation</a></div></main>
</body>
</html>
`);
}
console.log(`Страниц: ${counts.join(' + ')}, каталог ${outRoot}${siteUrl ? `, адрес ${siteUrl}` : ''}`);
