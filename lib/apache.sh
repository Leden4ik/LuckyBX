#!/bin/bash
# Apache за nginx: вариант для отдельного сайта, когда нужен .htaccess (перенос с хостинга или BitrixVM)
# или вход через Active Directory. nginx остаётся впереди, PHP — тот же PHP-FPM сайта.

apache_service() { [[ $OS_FAMILY == deb ]] && echo apache2 || echo httpd; }
apache_user()    { [[ $OS_FAMILY == deb ]] && echo www-data || echo apache; }
apache_logdir()  { [[ $OS_FAMILY == deb ]] && echo /var/log/apache2 || echo /var/log/httpd; }
apache_sitesdir() { [[ $OS_FAMILY == deb ]] && echo /etc/apache2/luckybx-sites || echo /etc/httpd/luckybx-sites; }
apache_installed() { command -v apachectl >/dev/null 2>&1 && [[ -f "$(apache_global_conf)" ]]; }
apache_global_conf() { [[ $OS_FAMILY == deb ]] && echo /etc/apache2/conf-available/luckybx.conf || echo /etc/httpd/conf.d/luckybx.conf; }

apache_render_global() {
	local w
	tune_calc
	# потоков хватает с запасом: держит их nginx, а PHP работает в FPM
	w=$(( $(conf_get LBX_FPM_MAX "$TUNE_FPM_MAX") * 10 )); ((w < 50)) && w=50; ((w > 400)) && w=400
	tpl_render "$LBX_TPL/apache-global.conf" "SITES_DIR=$(apache_sitesdir)" "MAX_WORKERS=$w" "SERVER_LIMIT=$(( (w + 24) / 25 ))" \
		>"$(apache_global_conf)"
}

stage_apache() {
	set -e
	install -d -m 755 "$(apache_sitesdir)"
	if [[ $OS_FAMILY == deb ]]; then
		pkg_install apache2
		a2dismod -q -f mpm_prefork mpm_worker >/dev/null 2>&1 || true
		a2enmod -q mpm_event proxy proxy_fcgi setenvif rewrite headers remoteip expires >/dev/null
		a2dissite -q 000-default >/dev/null 2>&1 || true
		echo "Listen 127.0.0.1:8090" >/etc/apache2/ports.conf
		apache_render_global
		a2enconf -q luckybx >/dev/null
	else
		pkg_install httpd
		sed -i 's/^Listen .*/Listen 127.0.0.1:8090/' /etc/httpd/conf/httpd.conf
		# заглушка «Testing 123» и обзор каталогов не нужны
		: >/etc/httpd/conf.d/welcome.conf; : >/etc/httpd/conf.d/autoindex.conf
		apache_render_global
	fi
	usermod -aG "$BX_USER" "$(apache_user)"
	apachectl configtest
	systemctl enable -q "$(apache_service)"
	systemctl restart "$(apache_service)"
	ss -ltn | grep -q '127.0.0.1:8090'
}

apache_site_conf() { echo "$(apache_sitesdir)/$1.conf"; }

apache_render_site() {
	local d="$1" a aliases=""
	for a in $(site_get "$d" ALIASES); do aliases+="    ServerAlias $a"$'\n'; done
	tpl_render "$LBX_TPL/apache-site.conf" "DOMAIN=$d" "ALIASES=${aliases%$'\n'}" "WWW=$(site_base "$d")/www" \
		"LOGDIR=$(apache_logdir)" "SOCK=$LBX_RUN/site-$(site_id "$d").sock" >"$(apache_site_conf "$d")"
}

# site_apache_set ДОМЕН y|n: переключить сайт между nginx + PHP-FPM и nginx + Apache
site_apache_set() {
	local d="$1" v="$2" f
	f=$(site_conf "$d")
	if [[ $v == y ]]; then
		if ! apache_installed; then
			ui_info "Apache ещё не установлен, ставлю (около минуты)"
			LBX_FORCE=1 run_stage apache || return 1
			conf_set LBX_APACHE y
		fi
		apache_render_site "$d"
		apachectl configtest >>"$LBX_LOG" 2>&1 || { rm -f "$(apache_site_conf "$d")"; ui_error "Apache не принял конфиг сайта, подробности в $LBX_LOG"; return 1; }
		systemctl reload "$(apache_service)"
		conf_set APACHE y "$f"
		site_apply_nginx "$d" || { conf_set APACHE n "$f"; return 1; }
		[[ -f "$(site_base "$d")/www/.htaccess" ]] || ui_warn "В корне сайта нет .htaccess: без него Apache не будет разбирать ЧПУ Битрикса. Он есть в стандартном дистрибутиве."
	else
		conf_set APACHE n "$f"
		site_apply_nginx "$d" || { conf_set APACHE y "$f"; return 1; }
		rm -f "$(apache_site_conf "$d")"
		apache_installed && systemctl reload "$(apache_service)"
	fi
	return 0
}

# сайты, которым нужен Apache: без них компонент можно выключить
apache_sites() { local x; for x in $(site_list); do [[ "$(site_get "$x" APACHE n)" == y ]] && echo "$x"; done; return 0; }
