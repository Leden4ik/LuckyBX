#!/bin/bash
# Проверки репозитория перед выпуском: права, синтаксис, версия, переводы строк, ключ, лишнее в архиве.
set -u
cd "$(dirname "$0")/.." || exit 1
fail=0
ok()  { echo "ок: $*"; }
bad() { echo "ОШИБКА: $*"; fail=1; }

for f in luckybx install.sh get.sh tools/release.sh tests/repo-checks.sh; do
	[[ "$(git ls-files -s -- "$f" | awk '{print $1}')" == 100755 ]] && ok "$f исполняемый" || bad "$f без права на запуск: git update-index --chmod=+x $f"
done

n=0
for f in luckybx install.sh get.sh lib/*.sh tools/*.sh tests/*.sh; do bash -n "$f" && n=$((n + 1)) || bad "синтаксис: $f"; done
ok "синтаксис bash, файлов $n"
if command -v php >/dev/null; then php -l tools/bxtool.php >/dev/null && ok "синтаксис bxtool.php" || bad "синтаксис bxtool.php"; fi

ver=$(grep -m1 -oP '^LBX_VERSION="\K[^"]+' lib/core.sh)
[[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && ok "версия $ver" || bad "LBX_VERSION не вида X.Y.Z: $ver"

# каждый файл lib подключён и в команде, и в установщике
for f in lib/*.sh; do
	for t in luckybx install.sh; do grep -qF "\$LBX_CODE/$f\"" "$t" || bad "$f не подключён в $t"; done
done

crlf=$(git ls-files --eol | awk '$1 == "i/crlf" || $1 == "i/mixed" {print $NF}' | head -n 5)
[[ -z "$crlf" ]] && ok "переводы строк LF" || bad "файлы с CRLF: $crlf"

# ключ выпусков: в get.sh тот же, что в репозитории
k_repo=$(cat assets/release-signers 2>/dev/null)
k_get=$(grep -m1 -oP "^SIGNERS='\K[^']+" get.sh)
if [[ -z "$k_repo$k_get" ]]; then bad "ключ выпусков ещё не создан (assets/release-signers и SIGNERS в get.sh)"
elif [[ "$k_repo" == "$k_get" ]]; then ok "ключ выпусков в get.sh и assets/release-signers один"
else bad "ключ выпусков в get.sh и assets/release-signers разный"; fi

# в архив выпуска не должны попасть рабочие записи
for f in tests/repo-checks.sh site/build.mjs; do
	[[ "$(git check-attr export-ignore -- "$f" | awk '{print $3}')" == set ]] && ok "$f не попадёт в архив" || bad "$f попадёт в архив выпуска"
done
# адреса серверов в том, что увидят все
ips=$(git ls-files | grep -v '^docs/' | xargs grep -nE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' 2>/dev/null \
	| grep -vE '127\.[0-9.]+|8\.8\.8\.8|0\.0\.0\.0|1\.1\.1\.1|203\.0\.113\.|198\.51\.100\.|192\.0\.2\.|255\.' | head -n 5)
[[ -z "$ips" ]] && ok "чужих адресов в коде нет" || bad "адреса в коде: $ips"

# английский перевод полный, переведённые файлы без ошибок
py=python3; $py -c 1 2>/dev/null || py=python
if $py -c 1 2>/dev/null; then
	if PYTHONUTF8=1 $py tools/lang.py check >/dev/null && PYTHONUTF8=1 $py tools/lang.py build >/dev/null; then
		for f in lang/en/luckybx lang/en/install.sh lang/en/lib/*.sh; do bash -n "$f" || bad "синтаксис: $f"; done
		ok "английский перевод"
	else bad "английский перевод: python3 tools/lang.py check"; fi
fi

# документация собирается, ссылки внутри неё целые
if command -v node >/dev/null; then
	node site/build.mjs >/dev/null && ok "документация" || bad "документация не собирается: node site/build.mjs"
fi

[[ -s LICENSE ]] && ok "LICENSE" || bad "нет LICENSE"
exit "$fail"
