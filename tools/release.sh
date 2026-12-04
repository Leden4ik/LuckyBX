#!/bin/bash
# Выпуск LuckyBX.
#   tools/release.sh build X.Y.Z КАТАЛОГ   собрать и подписать архив из HEAD, никуда не отправляя
#   tools/release.sh X.Y.Z                 выпуск на GitHub: версия, CHANGELOG, main, тег, подписанный архив
# Ключ подписи: LBX_SIGN_KEY, по умолчанию ~/.ssh/luckybx-release.
set -u
cd "$(dirname "$0")/.." || exit 1

die()  { echo "СТОП: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }
KEY="${LBX_SIGN_KEY:-$HOME/.ssh/luckybx-release}"
SIGNERS="${LBX_SIGNERS:-assets/release-signers}"
ID=luckybx-release

ver_ok() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "версия вида 0.1.0"; }

# каталог коммита вместе с английскими файлами: их в git нет, собираем и кладём в дерево
tree_en() { # tree_en КОММИТ
	local py=python3 idx f
	$py -c 1 2>/dev/null || py=python
	git diff --quiet "$1" -- luckybx install.sh lib tools lang || die "файлы отличаются от коммита, английский перевод собрался бы не из него"
	PYTHONUTF8=1 $py tools/lang.py check >&2 && PYTHONUTF8=1 $py tools/lang.py build >&2 || die "английский перевод не собран"
	idx=$(mktemp -u)
	GIT_INDEX_FILE="$idx" git read-tree "$1"
	for f in lang/en/luckybx lang/en/install.sh lang/en/lib/*.sh lang/en/tools/*.php; do
		case "$f" in *.sh|*.php) mode=100644 ;; *) mode=100755 ;; esac
		GIT_INDEX_FILE="$idx" git update-index --add --cacheinfo "$mode,$(git hash-object -w --no-filters "$f"),$f"
	done
	GIT_INDEX_FILE="$idx" git write-tree
	rm -f "$idx"
}

# собрать архив из коммита, посчитать суммы, подписать и сразу проверить подпись открытым ключом из репозитория
build() { # build ВЕРСИЯ КАТАЛОГ КОММИТ
	local ver="$1" out="$2" ref name="luckybx-$1.tar.gz"
	ref=$(tree_en "$3") && [[ -n "$ref" ]] || die "дерево выпуска не собрано"
	[[ -f "$KEY" ]] || die "нет ключа подписи $KEY"
	[[ -s "$SIGNERS" ]] || die "нет открытого ключа $SIGNERS"
	mkdir -p "$out" && out=$(cd "$out" && pwd) || die "нет каталога $out"   # путь вида C:/… tar принимает за адрес сервера
	git -c core.autocrlf=false -c tar.umask=0022 archive --format=tar.gz --prefix="luckybx-$ver/" -o "$out/$name" "$ref" || die "архив не собран"
	(cd "$out" && sha256sum "$name" | sed 's/ \*/  /' >SHA256SUMS) || die "суммы не посчитаны"
	rm -f "$out/SHA256SUMS.sig"
	ssh-keygen -Y sign -q -f "$KEY" -n "$ID" "$out/SHA256SUMS" || die "подпись не создана"
	ssh-keygen -Y verify -f "$SIGNERS" -I "$ID" -n "$ID" -s "$out/SHA256SUMS.sig" <"$out/SHA256SUMS" >/dev/null \
		|| die "подпись не подходит к $SIGNERS"
	local list f mode
	list=$(tar tvzf "$out/$name")
	for f in luckybx install.sh; do
		grep -qE "^-rwx.* luckybx-$ver/$f\$" <<<"$list" || die "в архиве у $f нет права на запуск"
	done
	grep -q " luckybx-$ver/assets/release-signers\$" <<<"$list" || die "в архиве нет assets/release-signers"
	grep -q " luckybx-$ver/lang/en/lib/core.sh\$" <<<"$list" || die "в архиве нет английских файлов"
	grep -q " luckybx-$ver/docs/" <<<"$list" && die "в архив попал каталог docs"
	[[ "$(tar xzOf "$out/$name" "luckybx-$ver/lib/core.sh" | grep -m1 -oP '^LBX_VERSION="\K[0-9.]+')" == "$ver" ]] || die "в архиве не та версия"
}

if [[ "${1:-}" == build ]]; then
	ver_ok "${2:-}"; [[ -n "${3:-}" ]] || die "укажите каталог"
	build "$2" "$3" HEAD
	cat "$3/SHA256SUMS"
	exit 0
fi

ver="${1:-}"; ver_ok "$ver"
command -v gh >/dev/null || die "нужен gh (GitHub CLI)"
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null) || die "gh не видит репозиторий"

step "Состояние ветки"
[[ "$(git branch --show-current)" == dev ]] || die "выпуск делается из ветки dev"
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || die "есть незакоммиченные изменения"
git fetch -q origin || die "git fetch не прошёл"
git rev-parse -q --verify "refs/tags/v$ver" >/dev/null && die "тег v$ver уже есть"

step "CHANGELOG и версия"
grep -q '^## Не выпущено$' CHANGELOG.md || die "в CHANGELOG.md нет раздела «## Не выпущено»"
notes=$(awk '/^## Не выпущено$/ {f=1; next} /^## /{f=0} f' CHANGELOG.md | sed '/./,$!d')
[[ -n "${notes//[[:space:]]/}" ]] || die "раздел «## Не выпущено» пустой"
echo "$notes"
sed -i "s/^## Не выпущено\$/## $ver, $(date +%d.%m.%Y)/" CHANGELOG.md
sed -i -E "s/^LBX_VERSION=\"[^\"]+\"$/LBX_VERSION=\"$ver\"/" lib/core.sh
git add CHANGELOG.md lib/core.sh
bash tests/repo-checks.sh || { git reset -q; git checkout -q -- CHANGELOG.md lib/core.sh; die "проверки репозитория"; }

step "Отправка"
git commit -q -m "Выпуск $ver" && git push -q origin dev || die "dev не отправлен"
git checkout -q main && git merge -q --ff-only dev && git push -q origin main || { git checkout -q dev; die "main не перемотан"; }
git checkout -q dev
git tag -a "v$ver" -m "LuckyBX $ver" && git push -q origin "v$ver" || die "тег не создан"

step "Архив и подпись"
dist=$(mktemp -d); name="luckybx-$ver.tar.gz"
build "$ver" "$dist" "v$ver"
printf '%s\n' "$notes" | gh release create "v$ver" --repo "$repo" --title "LuckyBX $ver" --notes-file - \
	"$dist/$name" "$dist/SHA256SUMS" "$dist/SHA256SUMS.sig" >/dev/null || die "выпуск не создан"
rm -rf "$dist"

step "Проверка того, что скачает сервер"
tmp=$(mktemp -d)
for f in "$name" SHA256SUMS SHA256SUMS.sig; do
	curl -fsSL "https://github.com/$repo/releases/download/v$ver/$f" -o "$tmp/$f" || die "$f не скачался"
done
ssh-keygen -Y verify -f "$SIGNERS" -I "$ID" -n "$ID" -s "$tmp/SHA256SUMS.sig" <"$tmp/SHA256SUMS" >/dev/null || die "подпись скачанного не сходится"
(cd "$tmp" && sha256sum -c --quiet SHA256SUMS) || die "сумма скачанного архива не совпадает"
rm -rf "$tmp"
echo; echo "Готово: https://github.com/$repo/releases/tag/v$ver"
