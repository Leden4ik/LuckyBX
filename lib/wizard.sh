#!/bin/bash
# Вопросы перед установкой. Ответы уходят в luckybx.conf, этапы читают их оттуда.
# Без вопросов (--unattended) те же ключи берутся из файла ответов или остаются по умолчанию.
# На каждом шаге «0» возвращает на предыдущий, на первом шаге отменяет установку.

WIZ_SITE=""; WIZ_DISTRO="none"; WIZ_DNS_BAD=""
WIZ_STEPS=(wiz_profile wiz_php wiz_db wiz_timezone wiz_components wiz_site)
WIZ_N=${#WIZ_STEPS[@]}

# шаги про сеть только когда есть о чём спрашивать: резолвер не отвечает, у сервера есть внешний IPv6
wiz_net_steps() {
	local ns extra=()
	# без dig net_dns_probe спрашивает резолвер сам, пакеты до подтверждения плана не ставим
	for ns in $(net_dns_upstream | head -n 3); do
		[[ "$(net_dns_probe "$ns")" == ok ]] || WIZ_DNS_BAD+=" $ns"
	done
	[[ -n "$WIZ_DNS_BAD" ]] && extra+=(wiz_dns)
	ip -6 addr show scope global 2>/dev/null | grep -q inet6 && extra+=(wiz_ipv6)
	((${#extra[@]})) || return 0
	WIZ_STEPS=(wiz_profile wiz_php wiz_db wiz_timezone "${extra[@]}" wiz_components wiz_site)
	WIZ_N=${#WIZ_STEPS[@]}
}

# версии PHP, которые можно выбрать: от самой старой, которую принимает Битрикс, до самой новой
PHP_CHOICES=(8.4 8.5 8.6 8.3 8.2)
declare -A PHP_NOTE=(
	[8.4]="по умолчанию, на ней прошли все проверки LuckyBX"
	[8.6]="вышла в ноябре 2026, Битрикс её поддержку пока не объявил"
	[8.5]="вышла в ноябре 2025"
	[8.3]="поддержка безопасности до конца 2027 года"
	[8.2]="самая старая, которую принимает Битрикс; поддержка заканчивается в конце 2026 года"
)

wizard_run() {
	local i=0
	wiz_net_steps
	ui_header "LuckyBX $LBX_VERSION"
	ui_info "Система: $OS_NAME, память $(mem_mb) МБ, ядер $(cpu_n)"
	ui_info "На любом шаге 0 возвращает назад. Прервать установку можно и позже: Ctrl+C."
	echo
	while ((i < WIZ_N)); do
		if "${WIZ_STEPS[i]}" "$((i + 1))"; then
			i=$((i + 1))
		elif ((i == 0)) || [[ "${UI_EOF:-0}" == 1 ]]; then
			# ввод кончился: «назад» по кругу через шаг без вопроса (база уже стоит) не закончится никогда
			ui_info "Установка отменена, ничего не изменено."
			exit 0
		else
			i=$((i - 1))
		fi
	done
	# выбор сайта сохраняем: если установка прервётся, продолжение создаст его само
	conf_set LBX_FIRST_SITE "$WIZ_SITE"
	conf_set LBX_FIRST_DISTRO "$WIZ_DISTRO"
	echo
}

wiz_title() { echo "Шаг $1 из $WIZ_N. $2"; }

wiz_profile() {
	UI_MENU_ZERO="Отменить установку"
	ui_menu "$(wiz_title "$1" "Для чего сервер")" 1 \
		"Сайт или интернет-магазин («1С-Битрикс: Управление сайтом»)" \
		"Корпоративный портал (коробка Битрикс24)" \
		"Свой набор: выберу компоненты сам"
	case $UI_MENU_CHOICE in
		0) return 1 ;;
		1) conf_set LBX_PROFILE site;   conf_set LBX_PUSH n ;;
		2) conf_set LBX_PROFILE portal; conf_set LBX_PUSH y ;;
		3) conf_set LBX_PROFILE custom ;;
	esac
}

# php_offer: версии, которые можно поставить на этой системе, в PHP_OFFER
php_offer() {
	local v
	PHP_OFFER=()
	for v in "${PHP_CHOICES[@]}"; do php_ready "$v" && PHP_OFFER+=("$v"); done
	return 0
}

wiz_php() {
	local items=() v
	php_offer
	for v in "${PHP_OFFER[@]}"; do items+=("PHP $v — ${PHP_NOTE[$v]}"); done
	UI_MENU_ZERO="Назад"
	UI_MENU_HEAD=("Другие версии можно добавить потом: luckybx php add")
	ui_menu "$(wiz_title "$1" "Версия PHP по умолчанию")" 1 "${items[@]}"
	((UI_MENU_CHOICE == 0)) && return 1
	conf_set LBX_PHP "${PHP_OFFER[UI_MENU_CHOICE-1]}"
}

wiz_db() {
	# базу выбирают один раз: данные сайтов из одной в другую сами не переедут
	if [[ "$(state_get database)" == done ]]; then
		ui_info "$(wiz_title "$1" "База данных"): уже установлена $(db_title), менять её нельзя."
		return 0
	fi
	UI_MENU_ZERO="Назад"
	ui_menu "$(wiz_title "$1" "База данных")" 1 \
		"MariaDB 11.8 — по умолчанию" \
		"Percona Server 8.4 — сборка MySQL, её использует BitrixVM"
	case $UI_MENU_CHOICE in
		0) return 1 ;;
		1) conf_set LBX_DB mariadb ;;
		2) conf_set LBX_DB percona ;;
	esac
}

wiz_timezone() {
	local cur zones=(Europe/Moscow Europe/Kaliningrad Europe/Samara Asia/Yekaterinburg Asia/Omsk Asia/Novosibirsk Asia/Krasnoyarsk Asia/Irkutsk Asia/Vladivostok) items=() z
	cur=$(os_timezone)
	items+=("Оставить как в системе: $cur")
	for z in "${zones[@]}"; do items+=("$z"); done
	items+=("Другой: введу сам")
	UI_MENU_ZERO="Назад"
	UI_MENU_HEAD=("Битрикс сверяет время PHP и базы, они получат этот же пояс")
	ui_menu "$(wiz_title "$1" "Часовой пояс")" 1 "${items[@]}"
	case $UI_MENU_CHOICE in
		0) return 1 ;;
		1) conf_set LBX_TZ "$cur" ;;
		"${#items[@]}")
			ui_input "Часовой пояс, например Europe/Moscow (пусто — назад)"
			[[ -n "$UI_INPUT" ]] || return 1
			local all; all=$(timedatectl list-timezones 2>/dev/null)
			if ! grep -qx "$UI_INPUT" <<<"$all"; then ui_warn "Нет такого часового пояса: $UI_INPUT"; wiz_timezone "$1"; return; fi
			conf_set LBX_TZ "$UI_INPUT" ;;
		*) conf_set LBX_TZ "${zones[UI_MENU_CHOICE-2]}" ;;
	esac
}

wiz_dns() {
	UI_MENU_ZERO="Назад"
	UI_MENU_HEAD=("Не отвечают DNS-резолверы:$WIZ_DNS_BAD" "Через них не скачаются пакеты и обновления Битрикса")
	ui_menu "$(wiz_title "$1" "DNS-резолверы")" 1 \
		"Заменить неработающие рабочими (${NET_DNS_PUBLIC// /, })" "Указать свои" "Не трогать resolv.conf"
	case $UI_MENU_CHOICE in
		0) return 1 ;;
		1) conf_set LBX_DNS auto ;;
		2)
			ui_input "Адреса через пробел, до трёх, например 1.1.1.1 77.88.8.8 (пусто — назад)"
			[[ -n "$UI_INPUT" ]] || return 1
			if ! net_dns_valid "$UI_INPUT"; then ui_warn "Это не похоже на адреса: $UI_INPUT"; wiz_dns "$1"; return; fi
			conf_set LBX_DNS "$UI_INPUT" ;;
		3) conf_set LBX_DNS keep ;;
	esac
}

wiz_ipv6() {
	UI_MENU_ZERO="Назад"
	UI_MENU_HEAD=("У сервера есть внешний IPv6-адрес. Если у хостера IPv6 работает плохо, пакеты и письма зависают" \
		"Поменять потом: luckybx server ipv6")
	ui_menu "$(wiz_title "$1" "IPv6")" 1 \
		"Как обычно: IPv4 первым, только если IPv6 у хостера не работает" "Всегда IPv4 первым, IPv6 не выключать" \
		"Выключить IPv6 на интерфейсах" "Выключить IPv6 в ядре (после установки нужна перезагрузка)"
	case $UI_MENU_CHOICE in
		0) return 1 ;;
		1) conf_set LBX_IPV6 auto ;;
		2) conf_set LBX_IPV6 prefer4 ;;
		3) conf_set LBX_IPV6 off ;;
		4) net_grub_ready || { wiz_ipv6 "$1"; return; }; conf_set LBX_IPV6 kernel ;;
	esac
}

wiz_components() {
	local pre="mail,firewall,protect,swap" comps c
	[[ "$(conf_get LBX_PUSH n)" == y ]] && pre+=",push"
	if [[ "$(conf_get LBX_PROFILE)" == custom ]]; then
		ui_checklist "$(wiz_title "$1" "Компоненты (0 — назад)")" "$pre" \
			push     "Push-сервер: чаты, уведомления и счётчики в реальном времени" \
			search   "Поиск OpenSearch: морфология и поиск по документам (нужно от 4 ГБ памяти, сейчас $(mem_mb) МБ)" \
			sphinx   "Поиск Sphinx: отдельная программа, работает на сервере с 2 ГБ памяти" \
			mail     "Почта: отправка писем с сайта через локальный postfix" \
			firewall "Файрвол: наружу открыты только SSH, 80 и 443" \
			protect  "Защита от подбора паролей к сайтам и SSH (fail2ban)" \
			swap     "Своп, если его нет (нужен при малой памяти)"
		[[ "${UI_CHECK_BACK:-0}" == 1 ]] && return 1
		comps=" $UI_CHECK_RESULT "
		for c in push search sphinx mail firewall protect swap; do
			if [[ $comps == *" $c "* ]]; then conf_set "LBX_${c^^}" y; else conf_set "LBX_${c^^}" n; fi
		done
	else
		conf_set LBX_MAIL y; conf_set LBX_FIREWALL y; conf_set LBX_PROTECT y; conf_set LBX_SWAP y
		UI_MENU_ZERO="Назад"
		ui_menu "$(wiz_title "$1" "Компоненты по профилю")" 1 \
			"Ставить: nginx, PHP-FPM, $(db_title), Redis, почта, файрвол, защита от подбора паролей$([[ "$(conf_get LBX_PUSH)" == y ]] && echo ', push-сервер')"
		((UI_MENU_CHOICE == 0)) && return 1
	fi
	return 0
}

wiz_site() {
	while true; do
		UI_MENU_ZERO="Назад"
		ui_menu "$(wiz_title "$1" "Первый сайт")" 1 "Создать сайт сейчас" "Не создавать, сделаю потом командой luckybx site add"
		case $UI_MENU_CHOICE in
			0) return 1 ;;
			2) WIZ_SITE=""; WIZ_DISTRO=none; return 0 ;;
		esac
		ui_input "Домен сайта без http://, например shop.example.ru (пусто — назад)"
		if [[ -z "$UI_INPUT" ]]; then [[ "${UI_EOF:-0}" == 1 ]] && return 1; continue; fi
		if ! [[ "${UI_INPUT,,}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
			ui_warn "Нужно доменное имя, например shop.example.ru"; continue
		fi
		WIZ_SITE="${UI_INPUT,,}"
		wizard_ask_distro "$([[ "$(conf_get LBX_PROFILE)" == portal ]] && echo 2 || echo 1)" || continue
		return 0
	done
}

# что положить в каталог сайта; 0 — назад (код возврата 1)
wizard_ask_distro() {
	local def=4
	[[ "$1" == 2 ]] && def=5
	UI_MENU_ZERO="Назад"
	ui_menu "Что скачать в каталог сайта" "$def" \
		"«Старт»" "«Стандарт»" "«Малый бизнес»" "«Бизнес»" "Битрикс24 (коробка)" \
		"bitrixsetup.php: выберу редакцию в браузере" \
		"restore.php: буду восстанавливать сайт из резервной копии" \
		"Ничего, файлы положу сам"
	case $UI_MENU_CHOICE in
		0) return 1 ;;
		1) WIZ_DISTRO=start ;; 2) WIZ_DISTRO=standard ;; 3) WIZ_DISTRO=small_business ;; 4) WIZ_DISTRO=business ;;
		5) WIZ_DISTRO=bitrix24 ;; 6) WIZ_DISTRO=setup ;; 7) WIZ_DISTRO=restore ;; 8) WIZ_DISTRO=none ;;
	esac
	return 0
}

# что будет сделано, перед подтверждением
wizard_plan() {
	local s
	ui_box_top "План установки"
	for s in "${LBX_STAGES[@]}"; do
		stage_wanted "$s" || continue
		case "$s" in
			system)
				ui_box_line "${LBX_STAGE_TITLE[$s]}, часовой пояс $(conf_get LBX_TZ "$(os_timezone)")"
				[[ "$(conf_get LBX_DNS auto)" != auto ]] && ui_box_line "  DNS-резолверы: $(conf_get LBX_DNS)"
				[[ "$(conf_get LBX_IPV6 auto)" != auto ]] && ui_box_line "  IPv6: $(conf_get LBX_IPV6)" ;;
			php) ui_box_line "PHP $(conf_get LBX_PHP 8.4), PHP-FPM" ;;
			database) ui_box_line "$(db_title)" ;;
			redis) ui_box_line "Redis: основной и отдельный под кеш" ;;
			*) ui_box_line "${LBX_STAGE_TITLE[$s]}" ;;
		esac
	done
	[[ -n "$WIZ_SITE" ]] && ui_box_line "Сайт $WIZ_SITE, дистрибутив: $WIZ_DISTRO"
	ui_box_bottom
}
