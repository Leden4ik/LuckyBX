#!/bin/bash
# Копии сайтов вне этого сервера: на другом сервере по SSH, в облаке S3 или в подключённой папке.
# Работает через restic: копии шифруются здесь, отправляется только то, что изменилось.
# В копию идут файлы сайта как есть и дамп базы из только что сделанной местной копии.
# Настройки и ключи лежат в $OFF_DIR, без пароля из $OFF_DIR/password копии не прочитать.

RESTIC_VER="0.20.0"
RESTIC_URL="${LBX_RESTIC_URL:-https://github.com/restic/restic/releases/download}"
RESTIC_DIR="/opt/luckybx-restic"
OFF_DIR="$LBX_ETC/offsite"
OFF_ENV="$OFF_DIR/env"
OFF_PASS="$OFF_DIR/password"
OFF_KEY="$OFF_DIR/id_ed25519"
OFF_HOSTS="$OFF_DIR/known_hosts"
OFF_CACHE="/var/cache/luckybx-offsite"
OFF_LOCK="$LBX_RUN/offsite.lock"

offsite_on() { [[ "$(conf_get LBX_OFFSITE)" == y ]]; }

offsite_where() {
	case "$(conf_get TYPE "" "$OFF_ENV")" in
		sftp) echo "$(conf_get HOST "" "$OFF_ENV"), папка $(conf_get DIR "" "$OFF_ENV")" ;;
		s3) conf_get URL "" "$OFF_ENV" ;;
		dir) echo "папка $(conf_get DIR "" "$OFF_ENV")" ;;
	esac
}
offsite_short() { if offsite_on; then offsite_where; else echo "выкл"; fi; }

# программа: скачать, сверить сумму, положить
offsite_install() {
	local arch sum new="$RESTIC_DIR/new.bz2"
	[[ "$(cat "$RESTIC_DIR/VERSION" 2>/dev/null)" == "$RESTIC_VER" && -x "$RESTIC_DIR/restic" ]] && return 0
	case "$(uname -m)" in
		x86_64) arch=amd64; sum=0ccd9fa7885074a24603b051e01bf9bd8b5e45d6a1791e9d9887e9e9372107f7 ;;
		aarch64) arch=arm64; sum=1188daded239bccb5952a01d2ad33e77a0d3dc34f9d9fc1e7fdda618d44938ef ;;
		*) ui_error "для процессора $(uname -m) программы для копий нет"; return 1 ;;
	esac
	command -v bunzip2 >/dev/null || pkg_install bzip2 >>"$LBX_LOG" 2>&1
	install -d -m 755 "$RESTIC_DIR"
	ui_step "Скачиваю программу для копий (restic $RESTIC_VER)"
	curl -fsSL --retry 4 --retry-delay 10 --retry-all-errors --max-time 600 -o "$new" \
		"$RESTIC_URL/v$RESTIC_VER/restic_${RESTIC_VER}_linux_$arch.bz2" 2>>"$LBX_LOG" || { ui_error "restic не скачался"; return 1; }
	[[ "$(sha256sum "$new" | awk '{print $1}')" == "$sum" ]] || { ui_error "Контрольная сумма restic не совпадает"; rm -f "$new"; return 1; }
	bunzip2 -c "$new" >"$RESTIC_DIR/restic.new" && chmod 755 "$RESTIC_DIR/restic.new" && mv -f "$RESTIC_DIR/restic.new" "$RESTIC_DIR/restic" \
		&& echo "$RESTIC_VER" >"$RESTIC_DIR/VERSION" || { ui_error "restic не распаковался"; return 1; }
	rm -f "$new"
}

# команда ssh до сервера с копиями
offsite_ssh_cmd() {
	echo "ssh -i $OFF_KEY -p $(conf_get PORT 22 "$OFF_ENV") -o BatchMode=yes -o IdentitiesOnly=yes -o UserKnownHostsFile=$OFF_HOSTS -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -o ServerAliveInterval=30 $(conf_get HOST "" "$OFF_ENV")"
}

# rs КОМАНДА...: restic с настройками этого сервера. Секреты идут через окружение, в списке процессов их не видно.
rs() {
	local opts=() kb
	kb=$(conf_get LBX_OFFSITE_KBPS 0)
	((kb > 0)) && opts+=(--limit-upload "$kb")
	(
		export RESTIC_PASSWORD_FILE="$OFF_PASS" RESTIC_CACHE_DIR="$OFF_CACHE" RESTIC_PROGRESS_FPS=0.1 GOGC=50
		case "$(conf_get TYPE "" "$OFF_ENV")" in
			sftp)
				RESTIC_REPOSITORY="sftp:$(conf_get HOST "" "$OFF_ENV"):$(conf_get DIR "" "$OFF_ENV")"
				opts+=(-o "sftp.command=$(offsite_ssh_cmd) -s sftp") ;;
			s3)
				RESTIC_REPOSITORY="s3:$(conf_get URL "" "$OFF_ENV")"
				AWS_ACCESS_KEY_ID=$(conf_get S3_KEY "" "$OFF_ENV"); AWS_SECRET_ACCESS_KEY=$(conf_get S3_SECRET "" "$OFF_ENV")
				export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
				[[ -z "$(conf_get S3_REGION "" "$OFF_ENV")" ]] || opts+=(-o "s3.region=$(conf_get S3_REGION "" "$OFF_ENV")") ;;
			dir) RESTIC_REPOSITORY=$(conf_get DIR "" "$OFF_ENV") ;;
		esac
		export RESTIC_REPOSITORY
		exec nice -n 10 ionice -c2 -n7 "$RESTIC_DIR/restic" --retry-lock 30m "${opts[@]}" "$@"
	)
}
# понятная причина из вывода restic
offsite_why() {
	local s; s=$(grep -v '^$' <<<"$1" | tail -n 1)
	case "$1" in
		*"Permission denied"*) echo "сервер не пустил по ключу" ;;
		*"repository does not exist"*|*"unable to open config file"*) echo "хранилища на месте нет: папка не подключена или удалена" ;;
		*"Could not resolve hostname"*|*"no such host"*) echo "адрес не найден" ;;
		*"Connection refused"*|*"connection refused"*) echo "сервер не отвечает на этом порту" ;;
		*"timed out"*|*"i/o timeout"*) echo "сервер не ответил вовремя" ;;
		*"HOST IDENTIFICATION HAS CHANGED"*) echo "у сервера сменился ключ SSH. Если его переустановили, удалите $OFF_HOSTS" ;;
		*"Access Denied"*|*AccessDenied*|*SignatureDoesNotMatch*|*InvalidAccessKeyId*) echo "облако не приняло ключи доступа" ;;
		*NoSuchBucket*|*"bucket does not exist"*) echo "такого бакета нет" ;;
		*"no space left"*|*"No space left"*|*QuotaExceeded*) echo "на сервере с копиями кончилось место" ;;
		*"Quota exceeded"*|*"quota exceeded"*) echo "на сервере с копиями кончилось место" ;;
		*"verification failed"*|*"does not match"*|*"hash mismatch"*|*"There were "*" error"*|*"contains errors"*)
			echo "часть данных в хранилище испорчена. Если нужно восстановить сайт, возьмите другую копию из списка" ;;
		*) echo "${s:-неизвестная ошибка}" ;;
	esac
}

# --- подключение --------------------------------------------------------------------------------
offsite_val_ok() { [[ "$1" =~ ^[^[:space:]\"\`\$\\]+$ ]]; }

# offsite_setup sftp ПОЛЬЗОВАТЕЛЬ@СЕРВЕР [ПАПКА] [--port N] | s3 https://ХОСТ/БАКЕТ[/ПАПКА] [--region R] | dir /ПАПКА
offsite_setup() {
	local type="$1" a="" b="" port=22 region="" k s v tmp old
	shift
	while (($#)); do
		case "$1" in
			--port) port="${2:-}"; shift; shift || true ;;
			--region) region="${2:-}"; shift; shift || true ;;
			-*) ui_error "Неизвестный параметр: $1"; return 1 ;;
			*) if [[ -z "$a" ]]; then a="$1"; else b="$1"; fi; shift ;;
		esac
	done
	for v in "$a" "$b" "$region"; do [[ -z "$v" ]] || offsite_val_ok "$v" || { ui_error "Недопустимые знаки в «$v»"; return 1; }; done
	case "$type" in
		sftp)
			[[ "$a" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+$ && "$port" =~ ^[0-9]+$ ]] || { ui_error "Нужно: luckybx backup offsite sftp пользователь@сервер [папка] [--port 22]"; return 1; } ;;
		s3) [[ "$a" =~ ^https?://[^/]+/[^/]+ ]] || { ui_error "Нужно: luckybx backup offsite s3 https://адрес-хранилища/бакет [--region регион]"; return 1; } ;;
		dir)
			[[ "$a" == /* && "$a" != / ]] || { ui_error "Нужен полный путь: luckybx backup offsite dir /mnt/backup"; return 1; }
			[[ "$a/" != "$BX_SITES_DIR"/* ]] || { ui_error "Папка лежит внутри папки сайтов, выберите другую"; return 1; } ;;
		*) ui_error "Нужно: luckybx backup offsite sftp, s3 или dir"; return 1 ;;
	esac
	offsite_install || return 1
	install -d -m 700 "$OFF_DIR"
	# прежние настройки вернём, если новые не подойдут
	tmp=$(mktemp -d "$OFF_DIR/old.XXXXXX"); old="$tmp"
	[[ -f "$OFF_ENV" ]] && cp -p "$OFF_ENV" "$old/env"
	[[ -f "$OFF_PASS" ]] && cp -p "$OFF_PASS" "$old/password"
	: >"$OFF_ENV"; chmod 600 "$OFF_ENV"
	conf_set TYPE "$type" "$OFF_ENV"
	case "$type" in
		sftp) conf_set HOST "$a" "$OFF_ENV"; conf_set PORT "$port" "$OFF_ENV"; conf_set DIR "${b:-luckybx}" "$OFF_ENV" ;;
		s3)
			k="${LBX_S3_KEY:-}"; s="${LBX_S3_SECRET:-}"
			if [[ -t 0 && -z "$k" ]]; then ui_input "Ключ доступа (Access Key ID)"; k="$UI_INPUT"; fi
			if [[ -t 0 && -z "$s" ]]; then ui_password "Секретный ключ (ввод не виден)"; s="$UI_PASSWORD"; fi
			if ! offsite_val_ok "$k" || ! offsite_val_ok "$s"; then
				offsite_revert "$old"; ui_error "Нужны ключи хранилища. Без вопросов: LBX_S3_KEY=... LBX_S3_SECRET=... luckybx backup offsite s3 ..."; return 1
			fi
			conf_set URL "${a%/}" "$OFF_ENV"; conf_set S3_KEY "$k" "$OFF_ENV"; conf_set S3_SECRET "$s" "$OFF_ENV"; conf_set S3_REGION "$region" "$OFF_ENV" ;;
		dir) conf_set DIR "${a%/}" "$OFF_ENV" ;;
	esac
	if ! { [[ $type != sftp ]] || offsite_ssh_access; } || ! offsite_repo; then offsite_revert "$old"; return 1; fi
	rm -rf "${old:?}"
	conf_set LBX_OFFSITE y
	conf_set LBX_OFFSITE_STATE ""
	event offsite.config "" ok "копии вне сервера: $(offsite_where)"
	ui_success "Копии будут уходить сюда: $(offsite_where)"
	if [[ $type == dir && "$(df -P "$a" 2>/dev/null | awk 'NR==2{print $1}')" == "$(df -P "$BX_SITES_DIR" | awk 'NR==2{print $1}')" ]]; then
		ui_warn "Эта папка на том же диске, что и сайты. Если диск пропадёт, пропадут и копии."
	fi
	systemctl is-enabled -q luckybx-backup.timer 2>/dev/null || backup_schedule on "$(conf_get LBX_BACKUP_AT 03:30)"
	offsite_key
	ui_info "Отправить первую копию сейчас: luckybx backup offsite run"
}
offsite_revert() {
	local old="$1" f
	for f in env password; do
		if [[ -f "$old/$f" ]]; then cp -p "$old/$f" "$OFF_DIR/$f"; else rm -f "$OFF_DIR/$f"; fi
	done
	rm -rf "${old:?}"
}

# вход на сервер по ключу: свой ключ, отдельный от других
offsite_ssh_access() {
	local host port out
	host=$(conf_get HOST "" "$OFF_ENV"); port=$(conf_get PORT 22 "$OFF_ENV")
	[[ -f "$OFF_KEY" ]] || ssh-keygen -q -t ed25519 -N '' -C "luckybx-backup@$(hostname -s)" -f "$OFF_KEY" || return 1
	ui_step "Подключаюсь к $host"
	# проверяем сразу sftp: на серверах только для копий обычных команд нет
	offsite_sftp_ok && return 0
	if [[ -t 0 ]] && command -v ssh-copy-id >/dev/null; then
		ui_info "Сейчас сервер спросит пароль. Он нужен один раз, чтобы добавить туда ключ."
		ssh-copy-id -i "$OFF_KEY.pub" -p "$port" -o "UserKnownHostsFile=$OFF_HOSTS" -o StrictHostKeyChecking=accept-new "$host" >/dev/null \
			|| ssh-copy-id -s -i "$OFF_KEY.pub" -p "$port" -o "UserKnownHostsFile=$OFF_HOSTS" -o StrictHostKeyChecking=accept-new "$host" >/dev/null || true
		offsite_sftp_ok && return 0
	fi
	out=$(offsite_sftp_try)
	ui_error "Не удалось зайти на $host: $(offsite_why "$out")"
	[[ "$out" == *"Permission denied"* ]] || return 1
	ui_info "Добавьте на том сервере в файл ~/.ssh/authorized_keys эту строку и повторите команду:"
	cat "$OFF_KEY.pub"
	return 1
}
offsite_sftp_try() { local c; read -ra c <<<"$(offsite_ssh_cmd)"; echo pwd | timeout 60 sftp -b - -P "$(conf_get PORT 22 "$OFF_ENV")" "${c[@]:1:2}" -o BatchMode=yes -o IdentitiesOnly=yes -o "UserKnownHostsFile=$OFF_HOSTS" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 "$(conf_get HOST "" "$OFF_ENV")" 2>&1; }
offsite_sftp_ok() { offsite_sftp_try >/dev/null; }

# хранилище: своё новое или уже готовое, тогда нужен пароль от него
offsite_repo() {
	local out rc i pass
	if [[ ! -s "$OFF_PASS" ]]; then (umask 077; gen_password 24 >"$OFF_PASS"); fi
	[[ -z "${LBX_OFFSITE_PASS:-}" ]] || (umask 077; printf '%s\n' "$LBX_OFFSITE_PASS" >"$OFF_PASS")
	for i in 1 2 3; do
		out=$(rs cat config 2>&1); rc=$?
		case $rc in
			0) ui_success "Здесь уже есть копии LuckyBX, пароль подошёл"; return 0 ;;
			10)
				out=$(rs init 2>&1) && { log "копии вне сервера: создано хранилище"; return 0; }
				ui_error "Хранилище не создалось: $(offsite_why "$out")"; return 1 ;;
			12)
				if [[ ! -t 0 || -n "${LBX_OFFSITE_PASS:-}" ]]; then
					ui_error "Здесь уже лежат копии с другим паролем. Укажите его: LBX_OFFSITE_PASS=... luckybx backup offsite ..., или выберите другую папку"; return 1
				fi
				ui_warn "Здесь уже лежат копии. Нужен пароль от них (или выберите другую папку)."
				ui_password "Пароль от копий"; pass="$UI_PASSWORD"
				[[ -n "$pass" ]] || return 1
				(umask 077; printf '%s\n' "$pass" >"$OFF_PASS") ;;
			*) ui_error "Хранилище недоступно: $(offsite_why "$out")"; return 1 ;;
		esac
	done
	ui_error "Пароль не подошёл"; return 1
}

offsite_key() {
	[[ -s "$OFF_PASS" ]] || { ui_error "Копии вне сервера ещё не настроены"; return 1; }
	echo
	ui_warn "Пароль от копий. Сохраните его не на этом сервере: без него копии не открыть, восстановить пароль нельзя."
	echo "  $(cat "$OFF_PASS")"
	echo
}

offsite_off() {
	conf_set LBX_OFFSITE n
	ui_success "Копии больше не уходят с сервера. То, что уже отправлено, осталось на месте, настройки и пароль тоже."
}

# --- отправка -------------------------------------------------------------------------------------
# offsite_push ДОМЕН КОПИЯ: отправить сайт. База берётся из готовой местной копии.
offsite_push() {
	local d="$1" dir="$2" base st out rc e ex=() t0=$SECONDS f
	base=$(site_base "$d"); st="$base/backup/.offsite"
	ui_step "Копия $d: отправляю ($(offsite_where))"
	# путь всегда один, тогда restic узнаёт прежнюю копию и не перечитывает всё заново
	rm -rf "${st:?}"; install -d -m 700 "$st"
	for f in "$dir"/*; do
		[[ "${f##*/}" == files.tar.* ]] || ln "$f" "$st/" 2>/dev/null || cp -p "$f" "$st/" || { offsite_fail "$d" "не хватило места"; return 1; }
	done
	# контрольная сумма дампа: по ней еженедельная проверка узнаёт, что он читается с той стороны
	if f=$(bk_file "$st" db.sql); then
		cp -p "$st/info.txt" "$st/info.new" && mv -f "$st/info.new" "$st/info.txt"
		echo "dbfile=${f##*/}" >>"$st/info.txt"; echo "dbsum=$(sha256sum "$f" | awk '{print $1}')" >>"$st/info.txt"
	fi
	for e in "${BACKUP_EXCLUDES[@]}"; do ex+=(--exclude "$base/www${e#.}"); done
	rs unlock >/dev/null 2>&1
	out=$(rs backup --host "$(hostname -f)" --tag "site:$d" "${ex[@]}" "$base/www" "$st" 2>&1); rc=$?
	rm -rf "${st:?}"
	printf '%s\n' "$out" | tail -n 20 >>"$LBX_LOG"
	# 3: часть файлов исчезла, пока шло копирование (Битрикс удалил временные). Копия при этом есть.
	if ((rc != 0 && rc != 3)); then offsite_fail "$d" "$(offsite_why "$out")"; return 1; fi
	if ((rc == 3)); then ui_warn "$d: часть файлов не прочиталась, подробности в $LBX_LOG"; fi
	conf_set OFFSITE_AT "$(date '+%F %H:%M')" "$(site_conf "$d")"; conf_set OFFSITE_ERR "" "$(site_conf "$d")"
	e=$(grep -oP 'Added to the repository: \K[0-9.]+ [A-Za-z]+( \([^)]*\))?' <<<"$out" | sed 's/ stored//; s/ (/, на той стороне заняло /; s/)//; s/KiB/КБ/g; s/MiB/МБ/g; s/GiB/ГБ/g; s/TiB/ТБ/g; s/ B/ байт/g; s/\.[0-9]*//g')
	event offsite.send "$d" ok "копия $d отправлена: ${e:-?}, $((SECONDS - t0)) с"
	ui_success "Копия $d отправлена за $((SECONDS - t0)) с: новых данных ${e:-?}"
}
offsite_fail() {
	conf_set OFFSITE_ERR "$2" "$(site_conf "$1")"
	event offsite.send "$1" fail "копия $1 не отправлена: $2"
	ui_error "Копия $1 не отправлена: $2"
}

# offsite_run [ДОМЕН]: свежая местная копия и отправка
offsite_run() {
	local d bad=0 list
	offsite_on || { ui_error "Копии вне сервера не настроены: luckybx backup offsite sftp|s3|dir ..."; return 1; }
	if [[ -n "${1:-}" ]]; then site_exists "$1" || { ui_error "Сайта $1 нет"; return 1; }; list="$1"; else list=$(site_list); fi
	for d in $list; do backup_run "$d" && offsite_push "$d" "$BACKUP_LAST" || bad=1; done
	((bad)) || offsite_clean
	return $bad
}

# старые копии: сколько дней, недель и месяцев хранить. У удалённого сайта последние копии остаются.
offsite_clean() {
	local k out last
	read -ra k <<<"$(conf_get LBX_OFFSITE_KEEP "7 4 6")"
	out=$(rs forget --host "$(hostname -f)" --group-by tags --keep-daily "${k[0]:-7}" --keep-weekly "${k[1]:-4}" --keep-monthly "${k[2]:-6}" 2>&1) \
		|| { offsite_state "старые копии не удаляются: $(offsite_why "$out")"; return 0; }
	# освобождение места и проверка раз в неделю: это долго
	last=$(conf_get LBX_OFFSITE_CHECKED)
	if [[ -n "$last" ]] && (($(date +%s) - $(date -d "$last" +%s 2>/dev/null || echo 0) < 7 * 86400 - 43200)); then return 0; fi
	out=$(rs prune 2>&1) || { offsite_state "место не освобождается: $(offsite_why "$out")"; return 0; }
	offsite_verify
}
offsite_state() {
	conf_set LBX_OFFSITE_STATE "${1//\"/}"
	[[ -z "$1" ]] || { event offsite.check "" fail "копии вне сервера: $1"; ui_warn "Копии вне сервера: $1"; }
}

# проверка: хранилище целое, данные читаются (до 10 ГБ все сразу, больше: по одной восьмой в неделю), дамп базы каждого сайта скачивается и совпадает
offsite_verify() {
	local out d id sum f bad="" line part=(--read-data)
	offsite_on || { ui_error "Копии вне сервера не настроены"; return 1; }
	ui_step "Проверяю копии: читаю их обратно"
	out=$(rs stats --json --mode raw-data 2>>"$LBX_LOG" | grep -oP '"total_size":\K[0-9]+')
	((${out:-0} < 10737418240)) || part=("--read-data-subset=$(( $(date +%s) / 604800 % 8 + 1 ))/8")
	out=$(rs check "${part[@]}" 2>&1) || bad="проверка не прошла, $(offsite_why "$out")"
	[[ -n "$bad" ]] && printf '%s\n' "$out" | tail -n 20 >>"$LBX_LOG"
	if [[ -z "$bad" ]]; then
		for d in $(site_list); do
			id=$(offsite_snapshots "$d" "$(hostname -f)" | tail -n 1 | cut -f1)
			[[ -n "$id" ]] || continue
			line=$(rs dump "$id" "$(site_base "$d")/backup/.offsite/info.txt" 2>>"$LBX_LOG") || { bad="копия $d не читается"; break; }
			f=$(sed -n 's/^dbfile=//p' <<<"$line"); sum=$(sed -n 's/^dbsum=//p' <<<"$line")
			[[ -n "$f" ]] || continue
			if [[ "$(rs dump "$id" "$(site_base "$d")/backup/.offsite/$f" 2>>"$LBX_LOG" | sha256sum | awk '{print $1}')" != "$sum" ]]; then
				bad="дамп базы $d в копии испорчен"; break
			fi
		done
	fi
	conf_set LBX_OFFSITE_CHECKED "$(date '+%F %H:%M')"
	offsite_state "$bad"
	[[ -z "$bad" ]] || return 1
	ui_success "Копии целые, базы сайтов читаются"
}

# --- список и восстановление -----------------------------------------------------------------------
# offsite_snapshots ДОМЕН [СЕРВЕР]: строки «номер, время, сервер, сайт, размер», старые сверху. Пустой домен: все сайты.
offsite_snapshots() {
	local v opts=(); v=$(php_versions_installed | tail -n 1) || true
	[[ -z "${1:-}" ]] || opts+=(--tag "site:$1")
	[[ -z "${2:-}" ]] || opts+=(--host "$2")
	rs snapshots --json "${opts[@]}" 2>>"$LBX_LOG" | "$(php_bin "$v")" -r '
		$a = json_decode(stream_get_contents(STDIN), true); if (!is_array($a)) exit(1);
		usort($a, fn($x, $y) => strtotime($x["time"]) <=> strtotime($y["time"]));
		date_default_timezone_set($argv[1] ?: "UTC");
		foreach ($a as $s) {
			$site = ""; foreach ($s["tags"] ?? [] as $t) if (str_starts_with($t, "site:")) $site = substr($t, 5);
			if ($site === "") continue;
			echo implode("\t", [$s["short_id"], date("Y-m-d H:i", strtotime($s["time"])), $s["hostname"], $site,
				round(($s["summary"]["total_bytes_processed"] ?? 0) / 1048576) . " МБ"]), "\n";
		}' "$(timedatectl show -p Timezone --value 2>/dev/null)"
}
offsite_list() {
	local out d
	offsite_on || { ui_error "Копии вне сервера не настроены"; return 1; }
	out=$(offsite_snapshots "${1:-}") || { ui_error "Список не получен: $(offsite_why "$(rs snapshots 2>&1)")"; return 1; }
	[[ -n "$out" ]] || { echo "  копий нет"; return 0; }
	while read -r d; do
		echo "  $d"
		awk -F'\t' -v d="$d" '$4 == d {printf "    %s  %s  %s  с сервера %s\n", $1, $2, $5, $3}' <<<"$out"
	done < <(cut -f4 <<<"$out" | sort -u)
}

# offsite_restore ДОМЕН [НОМЕР]: вернуть сайт из копии. Если сайта на этом сервере нет, он создаётся.
# Сначала всё скачивается, и только потом меняется сайт.
offsite_restore() {
	local d="$1" id="${2:-}" snap base tmp need free php link db out new=n cur="" f k v extra
	offsite_on || { ui_error "Копии вне сервера не настроены"; return 1; }
	snap=$(offsite_snapshots "$d") || { ui_error "Копии недоступны: $(offsite_why "$(rs snapshots 2>&1)")"; return 1; }
	if [[ -n "$id" ]]; then snap=$(awk -F'\t' -v id="$id" '$1 == id' <<<"$snap"); else snap=$(tail -n 1 <<<"$snap"); fi
	[[ -n "$snap" ]] || { ui_error "Нет такой копии у $d. Список: luckybx backup offsite list"; return 1; }
	id=$(cut -f1 <<<"$snap"); base=$(site_base "$d")
	site_exists "$d" || new=y
	if [[ "${LBX_YES:-0}" != 1 ]]; then
		if [[ $new == y ]]; then ui_confirm "Создать на этом сервере сайт $d из копии от $(cut -f2 <<<"$snap")?" y || { ui_cancel; return; }
		else ui_confirm "Вернуть сайт $d к копии от $(cut -f2 <<<"$snap")? Текущее состояние сначала сохранится отдельной копией." n || { ui_cancel; return; }; fi
	fi
	# место: скачанное лежит рядом с нынешними файлами, пока не заменит их
	out=$(rs stats --json --mode restore-size "$id" 2>>"$LBX_LOG")
	need=$(grep -oP '"total_size":\K[0-9]+' <<<"$out"); f=$(grep -oP '"total_file_count":\K[0-9]+' <<<"$out")
	# мелкие файлы занимают на диске больше своего размера, у Битрикса их сотни тысяч
	need=$(( ${need:-0} / 1024 + ${f:-0} * 4 ))
	# у готового сайта сначала делается страховочная копия, она сжата примерно втрое
	extra=0; [[ $new == y ]] || extra=$((need / 3))
	free=$(df -Pk "$BX_SITES_DIR" | awk 'NR==2{print $4}')
	if ((need + extra + 1048576 > free)); then ui_error "Мало места: нужно примерно $(((need + extra) / 1024 + 1024)) МБ, свободно $((free / 1024)) МБ"; return 1; fi
	install -d -o "$BX_USER" -g "$BX_USER" -m 750 "$BX_SITES_DIR"
	tmp=$(mktemp -d "$BX_SITES_DIR/.restore.XXXXXX")
	ui_step "Восстановление $d: скачиваю $((need / 1024)) МБ"
	out=$(rs restore "$id:$base/backup/.offsite" --target "$tmp/meta" 2>&1) && out=$(rs restore "$id:$base/www" --target "$tmp/www" 2>&1) \
		|| { ui_error "Копия не скачалась: $(offsite_why "$out")"; rm -rf "${tmp:?}"; return 1; }
	chown -R "$BX_USER:$BX_USER" "$tmp/www"; chmod 755 "$tmp/www"
	php=$(sed -n 's/^php=//p' "$tmp/meta/info.txt"); link=$(sed -n 's/^link=//p' "$tmp/meta/info.txt")
	if f=$(bk_file "$tmp/meta" db.sql); then
		[[ "$(sha256sum "$f" | awk '{print $1}')" == "$(sed -n 's/^dbsum=//p' "$tmp/meta/info.txt")" ]] || { ui_error "Дамп базы в копии испорчен, сайт не трогаю"; rm -rf "${tmp:?}"; return 1; }
		[[ "$f" != *.zst ]] || command -v zstd >/dev/null || pkg_install zstd >>"$LBX_LOG" 2>&1
	else f=""; fi
	if [[ $new == y ]]; then
		if [[ -n "$link" ]]; then
			site_exists "$link" || { ui_error "$d работает на ядре $link. Сначала восстановите $link"; rm -rf "${tmp:?}"; return 1; }
			out=$(site_add "$d" --link "$link" 2>&1)
		else
			php_installed "$php" || { ui_error "Сайт работал на PHP $php, а здесь его нет. Поставьте: luckybx php add $php"; rm -rf "${tmp:?}"; return 1; }
			out=$(site_add "$d" --php "$php" 2>&1)
		fi
		site_exists "$d" || { ui_error "Не удалось создать сайт $d: $(tail -n 1 <<<"$out")"; rm -rf "${tmp:?}"; return 1; }
		for k in ALIASES HTTP3 LOGIN_LIMIT URL_FOPEN COMPOSITE_NGINX CACHE; do
			v=$(conf_get "$k" "" "$tmp/meta/site.conf"); [[ -z "$v" ]] || conf_set "$k" "$v" "$(site_conf "$d")"
		done
		cp -p "$tmp/meta/site.conf" "$base/backup/site.conf.restored"
		if [[ -f "$tmp/meta/nginx.custom.conf" ]]; then
			install -d -m 755 /etc/nginx/luckybx
			install -m 644 "$tmp/meta/nginx.custom.conf" "/etc/nginx/luckybx/$d.custom.conf"
		fi
	else
		backup_run "$d" "before-restore" || { ui_error "Страховочная копия не получилась, восстановление не начинаю"; rm -rf "${tmp:?}"; return 1; }
		cur="$BACKUP_LAST"
	fi
	db=$(site_get "$d" DB_NAME)
	if [[ -n "$db" && -n "$f" ]]; then
		ui_step "Восстановление $d: база $db"
		backup_db_load "$db" "$f" || { ui_error "Загрузка базы прервалась.${cur:+ Текущее состояние лежит в $cur}"; rm -rf "${tmp:?}"; return 1; }
	fi
	ui_step "Восстановление $d: файлы"
	mv "$base/www" "$tmp/www.old"
	if ! mv "$tmp/www" "$base/www"; then mv "$tmp/www.old" "$base/www"; ui_error "Файлы не встали на место, вернул прежние"; rm -rf "${tmp:?}"; return 1; fi
	rm -rf "${tmp:?}"
	if [[ $new == y && -z "$link" ]]; then
		ui_step "Восстановление $d: подключение к новой базе, кеш, поиск"
		runuser -u "$BX_USER" -- install -d "$base/www/bitrix/cache" "$base/www/bitrix/managed_cache" "$base/www/bitrix/stack_cache" "$base/www/upload/tmp"
		out=$(runuser -u "$BX_USER" -- env BXROOT="$base/www" BXDOMAIN="$d" BXOLDDOMAIN="$d" BXIMPORT=y \
			BXDB="$db" BXDBUSER="$(site_get "$d" DB_USER)" BXDBPASS="$(site_get "$d" DB_PASS)" \
			"$(php_bin "$php")" "$LBX_CODE/tools/bxtool.php" clone-fix 2>&1)
		if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then
			log "восстановление $d: clone-fix: $out"; event offsite.restore "$d" fail "восстановление $d из копии вне сервера: настройка не прошла"; ui_error "Настройка сайта на новом сервере не прошла:"; sed 's/<[^>]*>//g' <<<"$out" | tail -n 5 >&2; return 1
		fi
		sed '$d' <<<"$out"
		conf_set FINISHED "$(date +%F)" "$(site_conf "$d")"
		site_finish "$d" >/dev/null || ui_warn "site finish для $d не прошёл, запустите его вручную: luckybx site finish $d"
	elif [[ $new == n ]]; then
		backup_after_restore "$d"
	fi
	if [[ $new == y ]]; then
		site_render_pool "$d" && systemctl reload-or-restart "$(php_service "$(site_get "$d" PHP)")"
		site_apply_nginx "$d" >/dev/null || ui_warn "nginx не принял настройки $d, проверьте свои правила: /etc/nginx/luckybx/$d.custom.conf"
	fi
	event offsite.restore "$d" ok "сайт $d восстановлен из копии $id вне сервера${cur:+, страховочная копия $cur}"
	ui_success "Сайт $d восстановлен из копии от $(cut -f2 <<<"$snap").${cur:+ Состояние до восстановления: $cur}"
	if [[ $new == y ]]; then
		f="$base/backup/site.conf.restored"
		echo "  Дальше:"
		echo "    1. Направьте домен на этот сервер и получите сертификат: luckybx site cert $d le"
		[[ "$(conf_get HTTPS_REDIRECT "" "$f")" != y ]] || echo "    Потом включите перенаправление на https, оно было включено: luckybx site option $d https_redirect on"
		[[ "$(conf_get APACHE "" "$f")" != y ]] || echo "    Сайт работал через Apache: luckybx site option $d apache on"
		[[ "$(conf_get MAIL_MODE "" "$f")" != smtp ]] || echo "    Почта уходила через $(conf_get SMTP_HOST "" "$f") от имени $(conf_get SMTP_USER "" "$f"): luckybx site mail $d smtp"
		[[ -z "$(conf_get SPHINX_TABLES "" "$f")" ]] || echo "    Поиск был через Sphinx, сейчас встроенный: luckybx comp sphinx on, потом luckybx site search $d sphinx"
		[[ "$(conf_get SEARCH "" "$f")" != y ]] || echo "    Поиск был через OpenSearch, сейчас встроенный: luckybx comp search on, потом luckybx site search $d opensearch"
	fi
}

# --- состояние ---------------------------------------------------------------------------------------
offsite_status() {
	local d at err
	if ! offsite_on; then
		echo "  копии вне сервера не настроены. Можно так:"
		echo "    luckybx backup offsite sftp пользователь@сервер [папка] [--port 22]"
		echo "    luckybx backup offsite s3 https://storage.yandexcloud.net/бакет"
		echo "    luckybx backup offsite dir /mnt/backup"
		return 0
	fi
	echo "  копии уходят сюда: $(offsite_where)"
	for d in $(site_list); do
		at=$(site_get "$d" OFFSITE_AT "ещё не отправлялся"); err=$(site_get "$d" OFFSITE_ERR)
		echo "    $d: $at"
		[[ -z "$err" ]] || echo "      последняя попытка не удалась: $err"
	done
	echo "  проверка чтением: $(conf_get LBX_OFFSITE_CHECKED "ещё не было")$([[ -z "$(conf_get LBX_OFFSITE_STATE)" ]] || echo ", ошибка: $(conf_get LBX_OFFSITE_STATE)")"
	read -ra k <<<"$(conf_get LBX_OFFSITE_KEEP "7 4 6")"
	echo "  хранится: по дням ${k[0]}, по неделям ${k[1]:-0}, по месяцам ${k[2]:-0}"
}
# для luckybx check
offsite_collect() {
	local d at err
	offsite_on || return 0
	for d in $(site_list); do
		at=$(site_get "$d" OFFSITE_AT); err=$(site_get "$d" OFFSITE_ERR)
		if [[ -n "$err" ]]; then
			echo "crit|offsite:$d|копия сайта $d не уходит с сервера: $err. Повторить: luckybx backup offsite run $d"
		elif site_young "$d"; then :
		elif [[ -z "$at" ]] || (($(date +%s) - $(date -d "$at" +%s 2>/dev/null || echo 0) > 129600)); then
			echo "warn|offsite:$d|копия сайта $d вне сервера $([[ -n "$at" ]] && echo "старая, от $at" || echo "ещё не отправлялась"): luckybx backup offsite run $d"
		fi
	done
	[[ -z "$(conf_get LBX_OFFSITE_STATE)" ]] || echo "crit|offsite-check|копии вне сервера: $(conf_get LBX_OFFSITE_STATE). Проверить: luckybx backup offsite check"
}

# после обновления LuckyBX: новая версия restic
offsite_upgrade() { offsite_on || return 0; offsite_install >>"$LBX_LOG" 2>&1; }

cmd_offsite() {
	local sub="${1:-}"; shift || true
	case "$sub" in
		"") offsite_status; return ;;
		sftp|s3|dir|run|check|restore) ;;
		list) offsite_list "${1:+${1,,}}"; return ;;
		key) offsite_key; return ;;
		off) offsite_off; return ;;
		*) ui_error "Неизвестная команда: backup offsite $sub"; return 1 ;;
	esac
	if [[ $sub == restore && -z "${1:-}" ]]; then ui_error "Укажите домен: luckybx backup offsite restore домен [номер]"; return 1; fi
	# две работы с копиями одновременно не нужны
	exec 8>"$OFF_LOCK"
	# по расписанию ждём, пока закончится начатое вручную
	if [[ -t 0 ]]; then flock -n 8; else flock -w 7200 8; fi || { ui_error "С копиями уже идёт работа, дождитесь конца"; return 1; }
	local rc=0
	case "$sub" in
		sftp|s3|dir) offsite_setup "$sub" "$@" || rc=1 ;;
		run) offsite_run "${1:+${1,,}}" || rc=1 ;;
		check) offsite_verify || rc=1 ;;
		restore) offsite_restore "${1,,}" "${2:-}" || rc=1 ;;
	esac
	exec 8>&-
	return $rc
}
