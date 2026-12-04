(function () {
	var root = document.documentElement;
	// тема: выбор пользователя важнее системной
	document.querySelector('.theme').addEventListener('click', function () {
		var dark = root.dataset.theme ? root.dataset.theme === 'dark' : matchMedia('(prefers-color-scheme: dark)').matches;
		root.dataset.theme = dark ? 'light' : 'dark';
		try { localStorage.setItem('lbx-theme', root.dataset.theme); } catch (e) {}
	});
	// разделы на телефоне
	var burger = document.querySelector('.burger');
	function menu(on) { document.body.classList.toggle('open', on); burger.setAttribute('aria-expanded', on); }
	burger.addEventListener('click', function () { menu(!document.body.classList.contains('open')); });
	document.querySelector('.shade').addEventListener('click', function () { menu(false); });
	var on = document.querySelector('.side a.on');
	if (on) { var s = document.querySelector('.side'); s.scrollTop = Math.max(0, on.offsetTop - s.clientHeight / 2); }
	// вопросики с пояснением: наведение, клавиатура, нажатие на телефоне
	var whys = document.querySelectorAll('.why');
	if (whys.length) {
		var tip = document.createElement('div'); tip.className = 'tip'; tip.hidden = true; tip.setAttribute('aria-hidden', 'true'); document.body.append(tip);
		var hide = function () { tip.hidden = true; };
		var place = function (b) {
			var r = b.getBoundingClientRect();
			tip.textContent = b.dataset.why; tip.hidden = false;
			var top = r.bottom + 8;
			if (top + tip.offsetHeight > innerHeight - 8) top = Math.max(8, r.top - tip.offsetHeight - 8);
			tip.style.top = top + 'px';
			tip.style.left = Math.max(12, Math.min(r.left - 20, innerWidth - tip.offsetWidth - 12)) + 'px';
		};
		var show = function (e) { place(e.currentTarget); };
		whys.forEach(function (b) {
			b.addEventListener('mouseenter', show); b.addEventListener('focus', show); b.addEventListener('click', show);
			b.addEventListener('mouseleave', hide); b.addEventListener('blur', hide);
		});
		// переход клавишей Tab сам прокручивает страницу: подсказка остаётся у выбранного вопросика
		addEventListener('scroll', function () {
			var a = document.activeElement;
			if (!tip.hidden && a && a.classList.contains('why')) place(a); else hide();
		}, { passive: true });
		document.addEventListener('keydown', function (e) { if (e.key === 'Escape') hide(); });
		document.addEventListener('click', function (e) { if (!e.target.closest('.why')) hide(); });
	}
	// копирование команд
	document.querySelectorAll('.copy').forEach(function (b) {
		b.addEventListener('click', function () {
			var t = b.parentNode.querySelector('code').textContent;
			var done = function () { b.textContent = document.body.dataset.copied; setTimeout(function () { b.textContent = document.body.dataset.copy; }, 1500); };
			if (navigator.clipboard) { navigator.clipboard.writeText(t).then(done); return; }
			var a = document.createElement('textarea'); a.value = t; document.body.append(a); a.select(); document.execCommand('copy'); a.remove(); done();
		});
	});
	// какой раздел сейчас на экране
	var links = [].slice.call(document.querySelectorAll('.toc a'));
	if (links.length) {
		var heads = links.map(function (a) { return document.getElementById(decodeURIComponent(a.hash.slice(1))); });
		var spy = function () {
			var k = 0;
			heads.forEach(function (h, i) { if (h && h.getBoundingClientRect().top < 140) k = i; });
			links.forEach(function (a, i) { a.classList.toggle('on', i === k); });
		};
		addEventListener('scroll', spy, { passive: true }); spy();
	}
	// поиск
	var dlg = document.querySelector('.search'), inp = dlg.querySelector('input'), box = dlg.querySelector('.hits'), sel = 0;
	function open() { if (!dlg.open) dlg.showModal(); inp.select(); }
	document.querySelector('.find').addEventListener('click', open);
	dlg.addEventListener('click', function (e) { if (e.target === dlg) dlg.close(); });
	document.addEventListener('keydown', function (e) {
		if ((e.ctrlKey || e.metaKey) && e.code === 'KeyK') { e.preventDefault(); open(); }
		else if (e.key === '/' && !/input|textarea/i.test(e.target.tagName)) { e.preventDefault(); open(); }
	});
	function esc(s) { return s.replace(/[&<>"]/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }
	function mark(s, words) {
		// слова длиннее трёх букв без последней буквы: так находятся и другие окончания
		return esc(s).replace(new RegExp('(' + words.map(function (w) { return esc(w).replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }).join('|') + ')', 'gi'), '<mark>$1</mark>');
	}
	function find() {
		var words = inp.value.toLowerCase().replace(/ё/g, 'е').split(/\s+/).filter(Boolean).map(function (w) { return w.length > 4 ? w.slice(0, -1) : w; });
		box.innerHTML = ''; sel = 0;
		if (!words.length) return;
		var res = [];
		(window.LBX_INDEX || []).forEach(function (r) {
			var page = r[2].toLowerCase().replace(/ё/g, 'е'), head = r[3].toLowerCase().replace(/ё/g, 'е'), text = r[4].toLowerCase().replace(/ё/g, 'е'), score = 0;
			for (var i = 0; i < words.length; i++) {
				var w = words[i], n = (head.indexOf(w) >= 0 ? 8 : 0) + (page.indexOf(w) >= 0 ? 5 : 0) + (text.indexOf(w) >= 0 ? 2 : 0);
				if (!n) return;
				score += n;
			}
			res.push([score, r, text]);
		});
		res.sort(function (a, b) { return b[0] - a[0]; });
		if (!res.length) { box.innerHTML = '<p class="none">' + document.body.dataset.none + '</p>'; return; }
		res.slice(0, 12).forEach(function (x) {
			var r = x[1], at = Math.max(0, x[2].indexOf(words[0]) - 40), a = document.createElement('a');
			a.href = r[0] + '.html' + (r[1] ? '#' + r[1] : '');
			a.innerHTML = '<b>' + mark(r[3] ? r[2] + ': ' + r[3] : r[2], words) + '</b><span>' + (at ? '...' : '') + mark(r[4].slice(at, at + 130), words) + '</span>';
			a.addEventListener('click', function () { dlg.close(); });
			box.append(a);
		});
		pick(0);
	}
	function pick(n) {
		var a = box.querySelectorAll('a');
		if (!a.length) return;
		sel = (n + a.length) % a.length;
		a.forEach(function (x, i) { x.classList.toggle('on', i === sel); });
		a[sel].scrollIntoView({ block: 'nearest' });
	}
	inp.addEventListener('input', find);
	inp.addEventListener('keydown', function (e) {
		if (e.key === 'ArrowDown') { e.preventDefault(); pick(sel + 1); }
		else if (e.key === 'ArrowUp') { e.preventDefault(); pick(sel - 1); }
		else if (e.key === 'Enter') { e.preventDefault(); var a = box.querySelectorAll('a')[sel]; if (a) a.click(); }
	});
})();
