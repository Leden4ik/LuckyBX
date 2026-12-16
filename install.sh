#!/bin/bash
# LuckyBX: установка окружения для 1С-Битрикс.
# Сначала вопросы по шагам, потом план, потом установка по этапам. Повторный запуск продолжает с места остановки.
set -uo pipefail

LBX_CODE="$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")"
# >>> язык: английские файлы собирает tools/lang.py при выпуске
# выбор берём из LBX_LANG, файла ответов или прошлой установки; спрашиваем, только если выбора ещё нет
if [[ -f "$LBX_CODE/lang/en/install.sh" ]]; then
	ask=1; prev=""
	for a in "$@"; do
		case "$a" in --unattended|--only|--from|--list|-h|--help) ask=0 ;; esac
		if [[ "$prev" == --config && -z "${LBX_LANG:-}" ]]; then LBX_LANG=$(grep -m1 -oP '^LBX_LANG="?\K(ru|en)' "$a" 2>/dev/null); fi
		prev="$a"
	done
	[[ -n "${LBX_LANG:-}" ]] || LBX_LANG=$(grep -m1 -oP '^LBX_LANG="\K[^"]*' "${LBX_ETC:-/etc/luckybx}/luckybx.conf" 2>/dev/null)
	if [[ -z "$LBX_LANG" && -t 0 ]] && ((ask)); then
		printf '\n  1) Русский\n  2) English\n\nЯзык / Language [1]: '
		read -r a; case "$a" in 2|[eE]*) LBX_LANG=en ;; *) LBX_LANG=ru ;; esac
	fi
	export LBX_LANG
	[[ "$LBX_LANG" == en ]] && exec bash "$LBX_CODE/lang/en/install.sh" "$@"
fi
# <<< язык
# shellcheck source=lib/ui.sh
. "$LBX_CODE/lib/ui.sh"
. "$LBX_CODE/lib/core.sh"
. "$LBX_CODE/lib/os.sh"
. "$LBX_CODE/lib/stages.sh"
. "$LBX_CODE/lib/site.sh"
. "$LBX_CODE/lib/cert.sh"
. "$LBX_CODE/lib/comp.sh"
. "$LBX_CODE/lib/mail.sh"
. "$LBX_CODE/lib/server.sh"
. "$LBX_CODE/lib/host.sh"
. "$LBX_CODE/lib/net.sh"
. "$LBX_CODE/lib/phpext.sh"
. "$LBX_CODE/lib/search.sh"
. "$LBX_CODE/lib/sphinx.sh"
. "$LBX_CODE/lib/backup.sh"
. "$LBX_CODE/lib/offsite.sh"
. "$LBX_CODE/lib/service.sh"
. "$LBX_CODE/lib/protect.sh"
. "$LBX_CODE/lib/apache.sh"
. "$LBX_CODE/lib/import.sh"
. "$LBX_CODE/lib/update.sh"
. "$LBX_CODE/lib/maint.sh"
. "$LBX_CODE/lib/api.sh"
. "$LBX_CODE/lib/errors.sh"
. "$LBX_CODE/lib/events.sh"
. "$LBX_CODE/lib/cloud.sh"
. "$LBX_CODE/lib/selfupdate.sh"
. "$LBX_CODE/lib/wizard.sh"

usage() {
	cat <<EOF
LuckyBX $LBX_VERSION, установка

  install.sh                      установка с вопросами
  install.sh --unattended         без вопросов, со значениями по умолчанию или из файла ответов
  install.sh --config ФАЙЛ        файл ответов (строки КЛЮЧ="значение")
  install.sh --site ДОМЕН [--distro ИМЯ]   сразу создать сайт (для --unattended)
  install.sh --only ЭТАП          выполнить один этап заново
  install.sh --from ЭТАП          выполнить этапы начиная с указанного
  install.sh --force              выполнить заново и готовые этапы
  install.sh --dry-run            показать план и ничего не делать
  install.sh --list               список этапов и их состояние

Ключи файла ответов:
  LBX_PHP="8.4"        версия PHP по умолчанию: 8.2, 8.3, 8.4, 8.5, 8.6
  LBX_DB="mariadb"     база: mariadb (MariaDB 11.8) или percona (Percona Server 8.4)
  LBX_TZ="Europe/Moscow"   часовой пояс
  LBX_DNS="auto"       DNS-резолверы: auto (заменить неработающие), keep (не трогать) или адреса через пробел
  LBX_IPV6="auto"      IPv6: auto, prefer4 (всегда IPv4 первым), off (выключить на интерфейсах), kernel (в ядре)
  LBX_PUSH="y"         push-сервер
  LBX_MAIL="y"         локальный postfix для писем с сайта
  LBX_FIREWALL="y"     файрвол
  LBX_SWAP="y"         создать своп, если его нет
  LBX_LANG="ru"        язык: ru или en
Дистрибутивы для --distro: start, standard, small_business, business, bitrix24, setup, restore, none
EOF
}

UNATTENDED=0; DRY=0; ONLY=""; FROM=""; ANSWERS=""; LIST=0
while (($#)); do
	case "$1" in
		--unattended) UNATTENDED=1 ;;
		--config) ANSWERS="${2:-}"; shift ;;
		--site) WIZ_SITE="${2:-}"; shift ;;
		--distro) WIZ_DISTRO="${2:-}"; shift ;;
		--only) ONLY="${2:-}"; shift ;;
		--from) FROM="${2:-}"; shift ;;
		--force) LBX_FORCE=1 ;;
		--dry-run) DRY=1 ;;
		--list) LIST=1 ;;
		-h|--help) usage; exit 0 ;;
		*) echo "Неизвестный параметр: $1" >&2; usage; exit 1 ;;
	esac
	shift
done

require_root
os_detect || { echo "Не удалось определить ОС или она не поддерживается" >&2; exit 1; }
os_supported; case $? in
	1) echo "$OS_NAME не поддерживается. Нужны Debian 12, 13, Ubuntu 22.04, 24.04, EL9 или EL10 (Alma, Rocky)." >&2; exit 1 ;;
	2) OS_UNTESTED=1 ;;
	*) OS_UNTESTED=0 ;;
esac
core_init
# --dry-run: ответы мастера пишем во временную копию настроек, настоящие не трогаем
if ((DRY)); then
	LBX_DRY_CONF=$(mktemp)
	cp -a "$LBX_CONF" "$LBX_DRY_CONF" 2>/dev/null || true
	LBX_CONF="$LBX_DRY_CONF"
	trap 'rm -f "$LBX_DRY_CONF"' EXIT
fi
[[ "${LBX_LANG:-}" == ru || "${LBX_LANG:-}" == en ]] && conf_set LBX_LANG "$LBX_LANG"

if ((LIST)); then
	for s in "${LBX_STAGES[@]}"; do printf '  %-10s %-36s %s\n' "$s" "${LBX_STAGE_TITLE[$s]}" "$(state_get "$s")"; done
	exit 0
fi
for s in "$ONLY" "$FROM"; do
	[[ -z "$s" || -n "${LBX_STAGE_TITLE[$s]:-}" ]] || { echo "Нет этапа «$s». Список: install.sh --list" >&2; exit 1; }
done

if [[ -n "$ANSWERS" ]]; then
	[[ -r "$ANSWERS" ]] || die "Файл ответов $ANSWERS не читается"
	while IFS= read -r line; do
		[[ "$line" =~ ^(LBX_[A-Z_]+)=\"?([^\"]*)\"?$ ]] && conf_set "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
	done <"$ANSWERS"
fi

((OS_UNTESTED)) && ui_warn "Установка на $OS_NAME не проверялась."
os_selinux_check "$UNATTENDED" "$DRY"

# вопросы задаём при первой установке; при --only и --from выбор уже сделан
if ((!UNATTENDED)) && [[ -z "$ONLY$FROM" ]]; then
	if [[ -n "$(state_get system)" ]] && ! ui_confirm "Установка уже начиналась. Задать вопросы заново?" n; then :; else wizard_run; fi
fi

# сайт, выбранный при прошлом запуске, если установка прерывалась
if [[ -z "$WIZ_SITE" ]]; then WIZ_SITE=$(conf_get LBX_FIRST_SITE); WIZ_DISTRO=$(conf_get LBX_FIRST_DISTRO none); fi
wizard_plan
((DRY)) && { ui_info "Это только план (--dry-run), ничего не меняю."; exit 0; }
if ((!UNATTENDED)); then ui_confirm "Начинаем?" y || exit 0; fi
# сайт из --site тоже запоминаем: если установка прервётся, продолжение создаст его само
[[ -n "$WIZ_SITE" && -z "$ONLY" ]] && { conf_set LBX_FIRST_SITE "$WIZ_SITE"; conf_set LBX_FIRST_DISTRO "$WIZ_DISTRO"; }

trap lbx_on_interrupt INT
log "установка: LuckyBX $LBX_VERSION на $OS_NAME"
started=0; [[ -z "$FROM" ]] && started=1
for s in "${LBX_STAGES[@]}"; do
	[[ -n "$ONLY" && "$s" != "$ONLY" ]] && continue
	[[ "$s" == "$FROM" ]] && started=1
	((started)) || continue
	stage_wanted "$s" || continue
	[[ -n "$ONLY$FROM" ]] && LBX_FORCE=1
	# без «||»: внутри него bash перестаёт соблюдать set -e в этапах
	run_stage "$s"
	if (($? != 0)); then warn_show; echo; ui_error "Установка остановлена. После исправления запустите install.sh ещё раз: продолжит с этого этапа."; exit 1; fi
done

if [[ -n "$WIZ_SITE" && -z "$ONLY" ]] && ! site_exists "${WIZ_SITE,,}"; then
	echo
	site_add "$WIZ_SITE" --distro "$WIZ_DISTRO" || exit 1
fi
[[ -z "$ONLY" ]] && conf_set LBX_FIRST_SITE ""
# IPv6 в режимах off и kernel ещё раз: nginx и Redis поставились уже после этапа system
if [[ "$(conf_get LBX_IPV6 auto)" != auto ]]; then
	net_ipv6_apply >/dev/null
	[[ "$(conf_get LBX_IPV6)" == kernel ]] && ! net_kernel_v6_off \
		&& warn_later "IPv6 выключится в ядре после перезагрузки: luckybx server reboot"
fi

warn_show
echo
ui_success "Готово. Управление сервером: команда luckybx"
