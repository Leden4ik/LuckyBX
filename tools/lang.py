#!/usr/bin/env python3
"""Английская версия программы из словаря lang/en.txt.

  tools/lang.py build   собрать lang/en/ (зовётся при сборке выпуска)
  tools/lang.py check   все ли строки переведены и не осталось ли русских
  tools/lang.py todo    показать строки без перевода в виде словаря

В словаре пары строк: сначала русская, под ней английская с отступом табуляцией. Вложенные $(...)
заменены на {1}, {2}; переменные остаются как есть. Код при этом не меняется, меняется только текст.
"""
import os
import re
import shutil
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, 'lang', 'en')
DICT = os.path.join(ROOT, 'lang', 'en.txt')
CYR = re.compile('[А-Яа-яЁё]')


def sources():
    out = ['luckybx', 'install.sh']
    out += sorted('lib/' + f for f in os.listdir(os.path.join(ROOT, 'lib')) if f.endswith('.sh'))
    out += ['tools/bxtool.php', 'tools/ostpl.php']
    return out


def read(path):
    with open(os.path.join(ROOT, path), encoding='utf-8', newline='') as f:
        return f.read().replace('\r\n', '\n')


class Bash:
    """Разбор bash ровно настолько, чтобы отличить текст от кода и комментариев."""

    def __init__(self, src, tr):
        self.s, self.n, self.tr = src, len(src), tr
        self.heredocs = []

    def run(self):
        out, i = self.code(0, None)
        return out

    def code(self, i, end):
        """Код до закрывающей скобки end (или до конца файла)."""
        s, out, depth, case = self.s, [], 0, 0
        start = True  # начало слова: только здесь # открывает комментарий
        while i < self.n:
            c = s[i]
            if c == end and depth == 0 and not (end == ')' and case):
                return ''.join(out), i
            if c == '#' and start:
                j = s.find('\n', i)
                j = self.n if j < 0 else j
                out.append(s[i:j])
                i = j
                continue
            if c == '\n' and self.heredocs:
                out.append(c)
                i += 1
                for tag, raw, strip in self.heredocs:
                    i = self.heredoc(i, tag, raw, strip, out)
                self.heredocs = []
                start = True
                continue
            if c == '\\':
                out.append(s[i:i + 2])
                i += 2
                start = False
                continue
            if c == "'":
                j = s.index("'", i + 1)
                out.append("'" + self.text(s[i + 1:j], [], 'single') + "'")
                i = j + 1
                start = False
                continue
            if c == '$' and s[i + 1:i + 2] == "'":
                j = i + 2
                while s[j] != "'":
                    j += 2 if s[j] == '\\' else 1
                out.append("$'" + self.text(s[i + 2:j], [], 'ansi') + "'")
                i = j + 1
                start = False
                continue
            if c == '"':
                t, i = self.dquote(i + 1)
                out.append(t)
                start = False
                continue
            if c == '$' and s[i + 1:i + 2] == '(':
                t, i = self.subst(i)
                out.append(t)
                start = False
                continue
            if c == '$' and s[i + 1:i + 2] == '{':
                t, i = self.brace(i)
                out.append(self.text(t, [], 'brace') if CYR.search(t) and '"' not in t else t)
                start = False
                continue
            m = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_]+)\2").match(s, i) if c == '<' and s[i + 2:i + 3] != '<' and s[i - 1:i] != '<' else None
            if m:
                self.heredocs.append((m.group(3), bool(m.group(2)), bool(m.group(1))))
                out.append(m.group(0))
                i = m.end()
                start = False
                continue
            w = re.compile(r'[A-Za-z_]+').match(s, i) if start else None
            if w:
                if w.group(0) == 'case':
                    case += 1
                elif w.group(0) == 'esac':
                    case -= 1
            if CYR.match(c):
                m = re.compile(r'[^\s"\'$;|&()<>`\\]+').match(s, i)
                out.append(self.text(m.group(0), [], 'word'))
                i = m.end()
                start = False
                continue
            if c == '(' and end == ')':
                # скобка внутри $(...): подоболочка, массив или арифметика
                depth += 1
            elif c == ')' and end == ')' and depth > 0:
                depth -= 1
            out.append(c)
            start = c in ' \t\n;|&()'
            i += 1
        return ''.join(out), i

    def subst(self, i):
        """$( ... ) или $(( ... )), i указывает на $."""
        if self.s[i:i + 3] == '$((':
            d, j = 2, i + 3
            while d:
                if self.s[j] == '(':
                    d += 1
                elif self.s[j] == ')':
                    d -= 1
                j += 1
            return self.s[i:j], j
        t, j = self.code(i + 2, ')')
        return '$(' + t + ')', j + 1

    def brace(self, i):
        d, j = 0, i
        while True:
            c = self.s[j]
            if c == '{' and self.s[j - 1] == '$':
                d += 1
            elif c == '}':
                d -= 1
                if d == 0:
                    return self.s[i:j + 1], j + 1
            elif c == '\\':
                j += 1
            elif c == '"' and d:
                pass
            j += 1

    def dquote(self, i):
        """Строка в двойных кавычках: вложенные $(...) становятся {n}."""
        s, buf, subs = self.s, [], []
        while True:
            c = s[i]
            if c == '"':
                return '"' + self.text(''.join(buf), subs, 'double') + '"', i + 1
            if c == '\\':
                buf.append(s[i:i + 2])
                i += 2
                continue
            if c == '$' and s[i + 1:i + 2] == '(':
                t, i = self.subst(i)
                subs.append(t)
                buf.append('\x00%d\x00' % len(subs))
                continue
            if c == '$' and s[i + 1:i + 2] == '{':
                t, i = self.brace(i)
                if '"' in t or not CYR.search(t):
                    if '"' in t or '$(' in t:
                        subs.append(self.inner(t))
                        buf.append('\x00%d\x00' % len(subs))
                    else:
                        buf.append(t)
                else:
                    if '$(' in t:
                        subs.append(self.inner(t))
                        buf.append('\x00%d\x00' % len(subs))
                    else:
                        buf.append(t)
                continue
            buf.append(c)
            i += 1

    def inner(self, t):
        """Перевести строки внутри ${...}, где есть свои кавычки или $(...)."""
        body = Bash(t[2:-1], self.tr)
        m = re.match(r'[A-Za-z_0-9!@#\[\]*]*(:?[-+=?]|/{1,2}|%{1,2}|#{1,2})?', t[2:-1])
        head = m.group(0)
        rest = t[2 + len(head):-1]
        if not CYR.search(rest):
            return t
        inner = Bash('"' + rest + '"', self.tr) if '"' not in rest else Bash(rest, self.tr)
        r = inner.run()
        return '${' + head + (r[1:-1] if '"' not in rest else r) + '}'

    def heredoc(self, i, tag, raw, strip, out):
        s = self.s
        while i < self.n:
            j = s.find('\n', i)
            j = self.n if j < 0 else j
            line = s[i:j]
            if (line.lstrip('\t') if strip else line) == tag:
                out.append(s[i:j])
                return j
            # комментарии внутри файлов настроек не переводим
            out.append(line if re.match(r'\s*[;#]', line) else self.text(line, [], 'heredoc'))
            out.append('\n')
            i = j + 1
        return i

    def text(self, t, subs, kind):
        if not CYR.search(t):
            r = t
        else:
            key = re.sub('\x00(\\d+)\x00', r'{\1}', t)
            r = self.tr(key, kind)
            if subs:
                r = re.sub(r'\{(\d+)\}', lambda m: '\x00%s\x00' % m.group(1), r)
        return re.sub('\x00(\\d+)\x00', lambda m: subs[int(m.group(1)) - 1], r)


def php(src, tr):
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith('//', i) or (c == '#' and src[i + 1:i + 2] != '['):
            j = src.find('\n', i)
            j = n if j < 0 else j
            out.append(src[i:j])
            i = j
        elif src.startswith('/*', i):
            j = src.index('*/', i) + 2
            out.append(src[i:j])
            i = j
        elif c in '\'"':
            j = i + 1
            while src[j] != c:
                j += 2 if src[j] == '\\' else 1
            t = src[i + 1:j]
            out.append(c + (tr(t, 'php' + c) if CYR.search(t) else t) + c)
            i = j + 1
        else:
            out.append(c)
            i += 1
    return ''.join(out)


def load():
    d, key = {}, None
    if not os.path.exists(DICT):
        return d
    with open(DICT, encoding='utf-8') as f:
        for num, line in enumerate(f, 1):
            line = line.rstrip('\r\n')
            if not line or line.startswith('#!'):
                continue
            if line.startswith('\t'):
                if key is None:
                    sys.exit('lang/en.txt:%d: перевод без русской строки' % num)
                d[key] = dec(line[1:])
                key = None
            else:
                key = dec(line)
    return d


# отступы и переводы строк внутри текста записываются видимо
def enc(t):
    return ('\\s' + t[1:] if t[:1] == ' ' else '\\t' + t[1:] if t[:1] == '\t' else t).replace('\n', '⏎').replace('\t', '⇥')


def dec(t):
    t = t.replace('⏎', '\n').replace('⇥', '\t')
    if t.startswith('\\s'):
        return ' ' + t[2:]
    if t.startswith('\\t'):
        return '\t' + t[2:]
    return t


def holes(t):
    v = re.findall(r'\{\d+\}|%[sd]|\\n', t)
    return sorted(v + ['$' + n for n in re.findall(r'\$\{?#?!?([A-Za-z_][A-Za-z_0-9]*|[0-9*@#?])', t)])


def translate(d, missing, bad):
    def tr(key, kind):
        v = d.get(key)
        if v is None:
            missing.setdefault(key, kind)
            return key
        if holes(key) != holes(v):
            bad.append((key, v))
        # кавычка в переводе сломала бы строку: двойную экранируем, одинарную в '...' не спрячешь
        if kind in ('double', 'php"', 'brace') and '"' not in key:
            v = re.sub(r'(?<!\\)"', r'\\"', v)
        if kind in ('single', 'ansi', "php'") and v.replace("\\'", '').count("'") != key.replace("\\'", '').count("'"):
            bad.append((key, v))
        # слово без кавычек: перевод из двух слов берём в кавычки
        if kind == 'word' and re.search(r'[\s;&|()<>]', v):
            v = '"' + v + '"'
        return v
    return tr


def ready(src):
    """Выбор языка в английских файлах не нужен, а каталог программы на два уровня выше."""
    src = re.sub(r'# >>> язык.*?# <<< язык\n', '', src, flags=re.S)
    return src.replace('LBX_CODE="$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")"',
                       'LBX_CODE="$(readlink -f -- "$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")/../..")"')


def process(d):
    missing, bad, res, used = {}, [], {}, set()
    base = translate(d, missing, bad)

    def tr(key, kind):
        used.add(key)
        return base(key, kind)
    for p in sources():
        src = ready(read(p))
        t = php(src, tr) if p.endswith('.php') else Bash(src, tr).run()
        res[p] = t
    return res, missing, bad, used


def identity(p):
    src = read(p)
    keep = lambda key, kind: key
    return src, (php(src, keep) if p.endswith('.php') else Bash(src, keep).run())


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else 'check'
    for p in sources():
        a, b = identity(p)
        if a != b:
            k = next((x for x in range(min(len(a), len(b))) if a[x] != b[x]), min(len(a), len(b)))
            sys.exit('%s: разбор меняет код у символа %d: %r -> %r' % (p, k, a[k - 40:k + 40], b[k - 40:k + 40]))
    d = load()
    res, missing, bad, used = process(d)
    if cmd == 'todo':
        for k in missing:
            print(enc(k))
        print('# строк без перевода: %d' % len(missing), file=sys.stderr)
        return
    for k, v in bad:
        print('переменные или кавычки не совпадают:\n  %s\n  %s' % (enc(k), enc(v)))
    extra = [k for k in d if k not in used]
    if cmd == 'check':
        for k in list(missing)[:20]:
            print('нет перевода: ' + enc(k))
        for k in extra[:20]:
            print('лишняя строка в словаре: ' + enc(k))
        print('строк: %d, без перевода: %d, лишних: %d, с ошибками: %d' % (len(used), len(missing), len(extra), len(bad)))
        sys.exit(1 if missing or bad or extra else 0)
    if cmd == 'build':
        if bad or missing:
            sys.exit('перевод неполный: без перевода %d, с ошибками %d' % (len(missing), len(bad)))
        if os.path.isdir(OUT):
            shutil.rmtree(OUT)
        for p, t in res.items():
            t = t.replace('$LBX_CODE/lib/', '$LBX_CODE/lang/en/lib/').replace('$LBX_CODE/tools/', '$LBX_CODE/lang/en/tools/')
            f = os.path.join(OUT, p)
            os.makedirs(os.path.dirname(f), exist_ok=True)
            with open(f, 'w', encoding='utf-8', newline='\n') as h:
                h.write(t)
            os.chmod(f, 0o755 if p in ('luckybx', 'install.sh') else 0o644)
        print('собрано файлов: %d, строк: %d' % (len(res), len(used)))


if sys.platform == 'win32':
    sys.stdout.reconfigure(encoding='utf-8')
    sys.stderr.reconfigure(encoding='utf-8')
main()
