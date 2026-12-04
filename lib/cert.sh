#!/bin/bash
# Сертификаты сайтов: Let's Encrypt, свой, самоподписанный.
# Let's Encrypt выпускает certbot из пакетов ОС, проверка через каталог /var/lib/luckybx/acme.

LBX_ACME_DIR=/var/lib/luckybx/acme

cert_tool_ensure() {
	command -v certbot >/dev/null 2>&1 || pkg_install certbot >>"$LBX_LOG" 2>&1 || return 1
	# продление: у Debian таймер certbot.timer, у EL certbot-renew.timer
	local t
	for t in certbot.timer certbot-renew.timer; do
		systemctl list-unit-files "$t" >/dev/null 2>&1 && systemctl enable -q --now "$t" 2>/dev/null && return 0
	done
	# таймера нет: продление через cron раз в сутки
	echo "17 4 * * * root certbot renew -q" >/etc/cron.d/luckybx-certbot
}

cert_names() { local d="$1" a out="$d"; for a in $(site_get "$d" ALIASES); do out+=" $a"; done; echo "$out"; }

# cert_selfsigned ДОМЕН: временный сертификат, пока нет настоящего
cert_make_selfsigned() {
	local d="$1" san="" n
	for n in $(cert_names "$d"); do san+="${san:+,}DNS:$n"; done
	openssl req -x509 -nodes -newkey rsa:2048 -days 365 -subj "/CN=$d" -addext "subjectAltName=$san" \
		-keyout "$LBX_SSL/$d.key" -out "$LBX_SSL/$d.crt" 2>/dev/null || return 1
	chmod 600 "$LBX_SSL/$d.key"
}

cert_use() { # cert_use ДОМЕН тип файл-серта файл-ключа
	local f; f=$(site_conf "$1")
	conf_set CERT "$3" "$f"; conf_set CERT_KEY "$4" "$f"; conf_set CERT_TYPE "$2" "$f"
}

# доходит ли запрос по имени до этого сервера: кладём файл в каталог проверки и забираем его по http
cert_check_reach() {
	local n="$1" token got
	token="lbx-$(gen_password 8)"
	install -d -m 755 "$LBX_ACME_DIR/.well-known/acme-challenge"
	echo "$token" >"$LBX_ACME_DIR/.well-known/acme-challenge/$token"
	got=$(curl -s -m 15 "http://$n/.well-known/acme-challenge/$token" 2>/dev/null)
	rm -f "$LBX_ACME_DIR/.well-known/acme-challenge/$token"
	[[ "$got" == "$token" ]]
}

cert_le() {
	local d="$1" email n args=() live
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	ui_step "Проверяю, что имена сайта указывают на этот сервер"
	for n in $(cert_names "$d"); do
		if cert_check_reach "$n"; then ui_success "$n: отвечает этот сервер"
		else
			ui_error "$n: запрос по http не дошёл до этого сервера. Проверьте A-запись в DNS и что порт 80 открыт."
			return 1
		fi
		args+=(-d "$n")
	done
	ui_step "Выпускаю сертификат Let's Encrypt"
	cert_tool_ensure || { ui_error "Не удалось поставить certbot"; return 1; }
	email=$(conf_get LBX_EMAIL)
	if [[ -n "$email" ]]; then args+=(-m "$email"); else args+=(--register-unsafely-without-email); fi
	if ! certbot certonly --webroot -w "$LBX_ACME_DIR" --cert-name "$d" "${args[@]}" \
		--non-interactive --agree-tos --keep-until-expiring --expand \
		--deploy-hook "systemctl reload nginx" >>"$LBX_LOG" 2>&1; then
		cert_le_explain
		return 1
	fi
	live="/etc/letsencrypt/live/$d"
	cert_use "$d" letsencrypt "$live/fullchain.pem" "$live/privkey.pem"
	site_apply_nginx "$d" || return 1
	ui_success "Сертификат Let's Encrypt для $d установлен, до $(cert_expiry "$d"). Продлевается сам."
	[[ "$(site_get "$d" HTTPS_REDIRECT n)" == y ]] || ui_info "Перенаправить посетителей на https: luckybx site option $d https_redirect on"
}

# Причина отказа: certbot 2.1 из Debian 12 вместо ответа сервера печатает «AttributeError: can't set attribute»,
# настоящая причина есть только в его собственном журнале
cert_le_explain() {
	local le=/var/log/letsencrypt/letsencrypt.log detail when
	detail=$(tail -n 400 "$le" 2>/dev/null | grep -o '"detail": "[^"]*"' | tail -n 1 | cut -d'"' -f4)
	if grep -q 'rateLimited\|too many certificates' <<<"$detail$(tail -n 60 "$LBX_LOG")"; then
		when=$(grep -o 'retry after [0-9-]* [0-9:]* UTC' <<<"$detail" | sed 's/retry after //')
		ui_error "Let's Encrypt отказал по лимиту: не больше 5 сертификатов в неделю на один и тот же набор имён."
		[[ -n "$when" ]] && ui_info "Повторить можно после $(date -d "$when" '+%F %H:%M' 2>/dev/null || echo "$when") по времени сервера."
		ui_info "До этого сайт работает с прежним сертификатом."
	elif [[ -n "$detail" ]]; then
		ui_error "Let's Encrypt не выдал сертификат: $detail"
	else
		ui_error "Let's Encrypt не выдал сертификат. Последние строки журнала:"
		tail -n 12 "$LBX_LOG" | sed 's/^/    /' >&2
	fi
}

# cert_own ДОМЕН СЕРТ КЛЮЧ: свой сертификат (цепочка в одном файле)
cert_own() {
	local d="$1" crt="$2" key="$3" a b
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -r "$crt" && -r "$key" ]] || { ui_error "Не читается файл сертификата или ключа"; return 1; }
	openssl x509 -in "$crt" -noout 2>/dev/null || { ui_error "$crt не похож на сертификат в формате PEM"; return 1; }
	a=$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | sha256sum)
	b=$(openssl pkey -in "$key" -pubout 2>/dev/null | sha256sum)
	[[ "$a" == "$b" ]] || { ui_error "Ключ не подходит к сертификату"; return 1; }
	openssl x509 -in "$crt" -noout -checkend 0 >/dev/null || ui_warn "Срок сертификата уже истёк"
	install -m 644 "$crt" "$LBX_SSL/$d.own.crt"
	install -m 600 "$key" "$LBX_SSL/$d.own.key"
	cert_use "$d" own "$LBX_SSL/$d.own.crt" "$LBX_SSL/$d.own.key"
	site_apply_nginx "$d" || return 1
	ui_success "Свой сертификат для $d установлен, до $(cert_expiry "$d")"
}

cert_self() {
	local d="$1"
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	cert_make_selfsigned "$d" || { ui_error "Не удалось создать сертификат"; return 1; }
	cert_use "$d" selfsigned "$LBX_SSL/$d.crt" "$LBX_SSL/$d.key"
	# с самоподписанным перенаправление на https и HSTS закрыли бы сайт в браузерах
	if [[ "$(site_get "$d" HTTPS_REDIRECT n)" == y ]]; then
		conf_set HTTPS_REDIRECT n "$(site_conf "$d")"
		site_render_pool "$d" && systemctl reload-or-restart "$(php_service "$(site_get "$d" PHP)")"
		ui_warn "Перенаправление на https выключено. Браузеры, которые уже видели заголовок HSTS, будут требовать https ещё до года"
	fi
	site_apply_nginx "$d" || return 1
	ui_success "Для $d снова самоподписанный сертификат"
}

cert_expiry() { openssl x509 -in "$(site_get "$1" CERT)" -noout -enddate 2>/dev/null | cut -d= -f2 | xargs -I{} date -d {} +%F 2>/dev/null; }

cert_type_text() {
	case "$(site_get "$1" CERT_TYPE)" in
		letsencrypt) echo "Let's Encrypt, до $(cert_expiry "$1")" ;;
		own) echo "свой, до $(cert_expiry "$1")" ;;
		*) echo "самоподписанный (браузер покажет предупреждение)" ;;
	esac
}
