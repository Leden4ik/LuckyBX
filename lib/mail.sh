#!/bin/bash
# Почта сайта: локальный postfix или внешний SMTP (Яндекс, Mail.ru, свой сервер) через msmtp.
# Для SMTP у сайта свой конфиг msmtp, читать его может только пользователь сайта: там пароль.

# Почта системных пользователей на имя сервера (bitrix@имя, root@имя) доставляется здесь же. Письма сайтов
# уходят с отправителем bitrix@имя, и без этого их возвраты и почта cron идут по SMTP на собственный внешний
# адрес, получают отказ и висят в очереди по 5 дней. Всё имя сервера локальным не делаю: оно часто совпадает
# с доменом сайта, а почта домена живёт где-то ещё (Яндекс, Mail.ru), и письма сайта туда должны уходить наружу.
mail_local_dest() {
	command -v postconf >/dev/null || return 0
	local h map=/etc/postfix/luckybx-local u type
	h=$(postconf -h myhostname 2>/dev/null); type=$(postconf -h default_database_type 2>/dev/null)
	[[ -n "$h" && "$h" != localhost ]] || return 0
	{ echo "# LuckyBX: системные адреса на имени сервера доставляются здесь же. Файл перезаписывается."
	  for u in root bitrix postmaster MAILER-DAEMON; do echo "$u@$h $u@localhost"; done; } >"$map"
	postmap "${type:-hash}:$map" || return 1
	postconf -e "virtual_alias_maps=${type:-hash}:$map"
	systemctl is-active -q postfix || return 0
	systemctl reload postfix
	# то, что уже застряло в очереди, пропустить заново через новые правила
	postsuper -r ALL deferred >/dev/null 2>&1; postqueue -f 2>/dev/null; true
}

site_msmtp_conf() { echo "$(site_base "$1")/.msmtprc"; }
site_sendmail() { echo "/usr/bin/msmtp -C $(site_msmtp_conf "$1") -t -i"; }
os_ca_bundle() { [[ $OS_FAMILY == el ]] && echo /etc/pki/tls/certs/ca-bundle.crt || echo /etc/ssl/certs/ca-certificates.crt; }

site_mail_show() {
	local d="$1"
	if [[ "$(site_get "$d" MAIL_MODE local)" == smtp ]]; then
		echo "  внешний SMTP: $(site_get "$d" SMTP_HOST):$(site_get "$d" SMTP_PORT), пользователь $(site_get "$d" SMTP_USER), отправитель $(site_get "$d" SMTP_FROM)"
		echo "  журнал отправки: $(site_base "$d")/logs/mail.log"
	else
		echo "  локальный postfix$([[ "$(conf_get LBX_MAIL y)" == y ]] || echo ' (выключен: luckybx comp mail on)')"
	fi
}

# site_mail_smtp ДОМЕН ХОСТ ПОРТ ПОЛЬЗОВАТЕЛЬ [ОТПРАВИТЕЛЬ]; пароль из LBX_SMTP_PASS или спрашивается
site_mail_smtp() {
	local d="$1" host="${2:-}" port="${3:-}" user="${4:-}" from="${5:-${4:-}}" pass="${LBX_SMTP_PASS:-}" f tls c
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -n "$host" && "$port" =~ ^[0-9]+$ && -n "$user" ]] || { ui_error "Нужно: luckybx site mail $d smtp хост порт пользователь [отправитель]"; return 1; }
	if [[ -z "$pass" ]]; then ui_password "Пароль SMTP для $user"; pass="$UI_PASSWORD"; fi
	[[ -n "$pass" ]] || { ui_error "Пароль пустой"; return 1; }
	command -v msmtp >/dev/null || pkg_install msmtp >>"$LBX_LOG" 2>&1 || { ui_error "Не удалось поставить msmtp"; return 1; }
	# 465: шифрование с первого байта; остальные порты: STARTTLS
	if [[ "$port" == 465 ]]; then tls=off; else tls=on; fi
	f=$(site_msmtp_conf "$d")
	(
		umask 077
		{
			echo "# LuckyBX: почта сайта $d через внешний SMTP. Файл перезаписывается командой luckybx."
			echo "defaults"
			echo "auth on"
			echo "tls on"
			echo "tls_starttls $tls"
			echo "tls_trust_file $(os_ca_bundle)"
			echo "logfile $(site_base "$d")/logs/mail.log"
			echo
			echo "account default"
			echo "host $host"
			echo "port $port"
			echo "from $from"
			echo "user $user"
			echo "password $pass"
		} >"$f"
	)
	chown "$BX_USER:$BX_USER" "$f"
	c=$(site_conf "$d")
	conf_set MAIL_MODE smtp "$c"; conf_set SMTP_HOST "$host" "$c"; conf_set SMTP_PORT "$port" "$c"
	conf_set SMTP_USER "$user" "$c"; conf_set SMTP_FROM "$from" "$c"
	site_render_pool "$d" && systemctl reload-or-restart "$(php_service "$(site_get "$d" PHP)")"
	site_cron_refresh "$d"
	event site.mail "$d" ok "сайт $d: почта через $host:$port"
	ui_success "Почта сайта $d теперь уходит через $host:$port"
	ui_info "Проверить: luckybx site mail $d test ваш@адрес"
	[[ -z "$(site_link "$d")" ]] || ui_info "Обычные письма этого сайта отправляет cron сайта $(site_link "$d"): подключите почтовый сервис и у него"
	ui_info "Адрес отправителя по умолчанию в настройках главного модуля Битрикса должен быть $from: многие SMTP-серверы не пропускают письма от чужого адреса."
}

site_mail_local() {
	local d="$1"
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	conf_set MAIL_MODE local "$(site_conf "$d")"
	site_render_pool "$d" && systemctl reload-or-restart "$(php_service "$(site_get "$d" PHP)")"
	site_cron_refresh "$d"
	rm -f "$(site_msmtp_conf "$d")"
	ui_success "Почта сайта $d снова уходит через локальный postfix"
}

# тестовое письмо тем же путём, каким его отправит сайт: от пользователя сайта, тем же sendmail
site_mail_test() {
	local d="$1" to="${2:-}" from out subj rc
	local -a cmd
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ "$to" == *@* ]] || { ui_error "Укажите адрес: luckybx site mail $d test адрес"; return 1; }
	if [[ "$(site_get "$d" MAIL_MODE local)" == smtp ]]; then
		from=$(site_get "$d" SMTP_FROM); cmd=(/usr/bin/msmtp -C "$(site_msmtp_conf "$d")" -t -i)
	else
		from="noreply@$d"; cmd=(/usr/sbin/sendmail -t -i)
	fi
	subj=$(printf '%s' "Проверка почты сайта $d" | base64 -w0)
	out=$( {
		echo "From: $from"
		echo "To: $to"
		echo "Subject: =?UTF-8?B?$subj?="
		echo "Content-Type: text/plain; charset=UTF-8"
		echo
		echo "Это письмо отправил LuckyBX с сервера $(hostname -f) тем же путём, каким отправляет сайт $d."
	} | runuser -u "$BX_USER" -- "${cmd[@]}" 2>&1 )
	rc=$?
	if ((rc == 0)); then ui_success "Письмо на $to передано на отправку. Если не пришло, загляните в спам и в журнал."
	else ui_error "Отправка не удалась: $out"; return 1; fi
}
