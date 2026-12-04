<?php
// Действия внутри установленного Битрикса. Запускает команда luckybx от пользователя сайта.
// Окружение: BXROOT (корень сайта), BXDOMAIN, BXPUSH (y, если стоит push-сервер), BXCACHE (files — кеш в файлах).
// php bxtool.php finish

$root = rtrim((string)getenv('BXROOT'), '/');
$domain = (string)getenv('BXDOMAIN');
$cmd = $argv[1] ?? '';
if ($root === '' || !is_file("$root/bitrix/.settings.php")) {
	fwrite(STDERR, "нет $root/bitrix/.settings.php\n");
	exit(1);
}

// Сообщения копим и печатаем после подключения ядра: оно стартует сессию,
// а после любого вывода это заканчивается ошибкой «headers have already been sent».
$GLOBALS['lbx_out'] = [];
function say(string $s): void { $GLOBALS['lbx_out'][] = '  ' . $s; }
function say_flush(): void
{
	foreach ($GLOBALS['lbx_out'] as $l) {
		echo $l, "\n";
	}
	$GLOBALS['lbx_out'] = [];
}

function settings_save(string $file, array $s): void
{
	if (!is_file($file . '.luckybx-orig')) {
		copy($file, $file . '.luckybx-orig');
	}
	$tmp = $file . '.tmp' . getmypid();
	file_put_contents($tmp, "<?php\nreturn " . var_export($s, true) . ";\n");
	rename($tmp, $file);
	if (function_exists('opcache_invalidate')) {
		opcache_invalidate($file, true);
	}
}

// кеш в Redis под кеш сайтов; префикс ключей у каждого сайта свой
function cache_is_redis(array $s): bool
{
	return str_contains((string)($s['cache']['value']['type']['class_name'] ?? ''), 'Redis');
}
function cache_redis(array &$s, string $domain): bool
{
	if (!file_exists('/run/redis-cache/redis.sock') || !extension_loaded('redis')) {
		return false;
	}
	$sid = preg_replace('/[^a-z0-9]/', '_', strtolower($domain));
	$s['cache'] = ['value' => [
		'type' => ['class_name' => '\\Bitrix\\Main\\Data\\CacheEngineRedis', 'extension' => 'redis'],
		'redis' => ['host' => '/run/redis-cache/redis.sock', 'port' => 0],
		'sid' => $sid . '#01',
		'serializer' => extension_loaded('igbinary') ? 2 : 1,
	], 'readonly' => false];
	return true;
}

$file = "$root/bitrix/.settings.php";
$s = include $file;

// pull-off: push-сервер выключен, сайт не должен пытаться в него публиковать
if ($cmd === 'pull-off') {
	if (isset($s['pull']['value'])) {
		$s['pull']['value']['nginx'] = 'N';
		$s['pull']['value']['push'] = 'N';
		$s['pull']['value']['websocket'] = 'N';
		settings_save($file, $s);
	}
	echo "ok\n";
	exit(0);
}

// dbfix: исправить структуру базы так же, как кнопка «Исправить» в «Проверке системы»
if ($cmd === 'dbfix') {
	$_SERVER['DOCUMENT_ROOT'] = $root;
	$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
	define('NO_KEEP_STATISTIC', true);
	define('NOT_CHECK_PERMISSIONS', true);
	require "$root/bitrix/modules/main/include/prolog_before.php";
	require_once "$root/bitrix/modules/main/classes/general/site_checker.php";
	IncludeModuleLangFile("$root/bitrix/modules/main/admin/site_checker.php");
	// проверка идёт по таблицам порциями и запоминает, где остановилась; гоняем до конца
	$run = function (int $fix, ?string &$out = null): string {
		$t = new CSiteCheckerTest(0, 0, $fix);
		$out = '';
		for ($i = 0; $i < 1000; $i++) {
			ob_start();
			$t->check_mysql_table_structure();
			$out .= ob_get_clean();
			if (empty($t->arTestVars['last_value'])) {
				break;
			}
		}
		return trim(html_entity_decode(strip_tags(str_replace('<br>', ' ', (string)$t->strResult))));
	};
	$run(3);
	// Смену точности decimal и знака у поля проверка сама не делает, только показывает запрос.
	// У свежей установки так остаются b_sale_recurring.PRICE decimal(10,0) (теряются копейки) и
	// b_mail_message_delete_queue.PK. На пустой таблице такой запрос ничего не теряет, выполняем его;
	// где уже есть данные, оставляем как есть, расхождение будет видно в отчёте.
	// Проход по всем таблицам дорогой: на каждую проверка создаёт и удаляет временную копию, у портала на
	// Percona это минуты. Поэтому проходов два: исправление и проверка, а остаток после запросов ниже
	// считаем сами, без третьего прохода.
	$result = $run(0, $out);
	$fixed = 0;
	$conn = \Bitrix\Main\Application::getConnection();
	foreach (explode("\n", html_entity_decode(strip_tags(str_replace('<br>', "\n", $out)))) as $line) {
		if (preg_match('/^\s*(ALTER TABLE `(b_\w+)` CHANGE `\w+` `\w+` [^;]+);?\s*$/', $line, $m)) {
			if ($conn->query('SELECT 1 FROM `' . $m[2] . '` LIMIT 1')->fetch()) {
				continue;
			}
			$conn->queryExecute($m[1]);
			$fixed++;
			continue;
		}
		// Первичный ключ по префиксам вместо полных полей: так создаёт таблицу сам установщик модуля
		// (b_mail_domain_email: LOGIN(50), DOMAIN(50)), а проверка сверяет с описанием, где поля целиком.
		// Полный ключ мягче префиксного, данные ему всегда подходят; но перестраиваем только пустую таблицу.
		// строка отчёта: «В таблице b_mail_domain_email отсутствует индекс PRIMARY (login,domain)»
		if (preg_match('/\b(b_\w+)\b.*\bPRIMARY\s+\(([\w,]+)\)/u', $line, $m)) {
			$tbl = $m[1];
			$want = explode(',', strtoupper($m[2]));
			$cols = [];
			$bytes = 0;
			$rs = $conn->query("SELECT s.COLUMN_NAME, s.SUB_PART, c.CHARACTER_MAXIMUM_LENGTH FROM information_schema.STATISTICS s
				JOIN information_schema.COLUMNS c ON c.TABLE_SCHEMA = s.TABLE_SCHEMA AND c.TABLE_NAME = s.TABLE_NAME AND c.COLUMN_NAME = s.COLUMN_NAME
				WHERE s.TABLE_SCHEMA = DATABASE() AND s.TABLE_NAME = '" . $conn->getSqlHelper()->forSql($tbl) . "' AND s.INDEX_NAME = 'PRIMARY'
				ORDER BY s.SEQ_IN_INDEX");
			$prefixed = false;
			while ($r = $rs->fetch()) {
				$cols[] = strtoupper($r['COLUMN_NAME']);
				$prefixed = $prefixed || $r['SUB_PART'] !== null;
				$bytes += 4 * (int)$r['CHARACTER_MAXIMUM_LENGTH'];
			}
			// предел длины ключа InnoDB 3072 байта, utf8mb4 до 4 байт на символ
			if ($cols !== $want || !$prefixed || $bytes > 3072 || $conn->query('SELECT 1 FROM `' . $tbl . '` LIMIT 1')->fetch()) {
				continue;
			}
			$conn->queryExecute('ALTER TABLE `' . $tbl . '` DROP PRIMARY KEY, ADD PRIMARY KEY (`' . implode('`, `', $cols) . '`)');
			$fixed++;
		}
	}
	if ($fixed) {
		echo "  поля и ключи в пустых таблицах приведены к описанию ядра: $fixed\n";
		if (preg_match('/Всего (\d+)/u', $result, $m)) {
			$left = (int)$m[1] - $fixed;
			$result = $left > 0 ? "осталось расхождений: $left, сама проверка их не исправляет" : '';
		}
	}
	echo '  структура базы после исправления: ', $result ?: 'без ошибок', "\n";
	echo "ok\n";
	exit(0);
}

// db-password: новый пароль базы (BXDBPASS) в .settings.php и dbconn.php. Сам пароль в базе меняет luckybx.
// Знаки в пароле только из gen_db_password: без $ и \, поэтому в "…" PHP и в замене preg_replace он безопасен.
if ($cmd === 'db-password') {
	$pass = (string)getenv('BXDBPASS');
	if ($pass === '' || preg_match('/[$\\\\"\'`]/', $pass)) {
		echo "пароль пустой или с недопустимыми знаками\n";
		exit(1);
	}
	$s['connections']['value']['default']['password'] = $pass;
	settings_save($file, $s);
	$dbconn = "$root/bitrix/php_interface/dbconn.php";
	if (is_file($dbconn)) {
		$t = (string)file_get_contents($dbconn);
		$t = preg_replace('/(\$DBPassword\s*=\s*)(["\']).*?\2/', '${1}"' . $pass . '"', $t);
		file_put_contents($dbconn, $t);
		if (function_exists('opcache_invalidate')) {
			opcache_invalidate($dbconn, true);
		}
	}
	echo "ok\n";
	exit(0);
}

// admin-list: администраторы сайта строками «логин|почта|активен»
// admin-password: новый пароль пользователю BXLOGIN, пароль в BXNEWPASS (не в аргументах: их видно в ps).
// Заодно сбрасываются неудачные попытки входа, иначе после подбора вход остаётся заблокированным.
if ($cmd === 'admin-list' || $cmd === 'admin-password') {
	$_SERVER['DOCUMENT_ROOT'] = $root;
	$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
	define('NO_KEEP_STATISTIC', true);
	define('NOT_CHECK_PERMISSIONS', true);
	require "$root/bitrix/modules/main/include/prolog_before.php";
	if ($cmd === 'admin-list') {
		$by = 'id';
		$order = 'asc';
		$rs = CUser::GetList($by, $order, ['GROUPS_ID' => [1]], ['FIELDS' => ['ID', 'LOGIN', 'EMAIL', 'ACTIVE']]);
		while ($u = $rs->Fetch()) {
			echo $u['LOGIN'], '|', $u['EMAIL'], '|', $u['ACTIVE'], "\n";
		}
		echo "ok\n";
		exit(0);
	}
	$login = (string)getenv('BXLOGIN');
	$pass = (string)getenv('BXNEWPASS');
	$u = $login !== '' ? CUser::GetByLogin($login)->Fetch() : false;
	if (!$u) {
		echo "нет пользователя с логином «{$login}»\n";
		exit(1);
	}
	$user = new CUser();
	if (!$user->Update($u['ID'], ['PASSWORD' => $pass, 'CONFIRM_PASSWORD' => $pass, 'LOGIN_ATTEMPTS' => 0, 'BLOCKED' => 'N'])) {
		echo 'Битрикс не принял пароль: ', trim(strip_tags(str_replace('<br>', ' ', (string)$user->LAST_ERROR))), "\n";
		exit(1);
	}
	if ($u['ACTIVE'] !== 'Y') {
		echo "  пользователь {$login} отключён в Битриксе: войти под ним не получится, пока его не включат\n";
	}
	echo "ok\n";
	exit(0);
}

// opt МОДУЛЬ ИМЯ [ЗНАЧЕНИЕ]: прочитать или записать опцию модуля Битрикса (последняя строка вывода — значение)
if ($cmd === 'opt') {
	$_SERVER['DOCUMENT_ROOT'] = $root;
	$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
	define('NO_KEEP_STATISTIC', true);
	define('NOT_CHECK_PERMISSIONS', true);
	define('BX_CRONTAB', true);
	require "$root/bitrix/modules/main/include/prolog_before.php";
	[, , $module, $name] = $argv + [null, null, '', ''];
	if (!\Bitrix\Main\ModuleManager::isModuleInstalled($module)) {
		echo "нет модуля\n";
		exit(0);
	}
	if (isset($argv[4])) {
		COption::SetOptionString($module, $name, $argv[4]);
	}
	echo COption::GetOptionString($module, $name), "\n";
	exit(0);
}

// clone-fix: копия сайта переходит на свою базу, теряет чужой кеш и поисковый индекс, получает свой домен
if ($cmd === 'clone-fix') {
	$db = (string)getenv('BXDB');
	$dbUser = (string)getenv('BXDBUSER');
	$dbPass = (string)getenv('BXDBPASS');
	$old = (string)getenv('BXOLDDOMAIN');
	if ($db === '' || $dbUser === '' || $old === '') {
		echo "не заданы BXDB, BXDBUSER или BXOLDDOMAIN\n";
		exit(1);
	}
	$c = &$s['connections']['value']['default'];
	$c['host'] = 'localhost';
	$c['database'] = $db;
	$c['login'] = $dbUser;
	$c['password'] = $dbPass;
	unset($c);
	// кеш оригинала: его настроит site finish уже со своим префиксом
	unset($s['cache']);
	$import = getenv('BXIMPORT') === 'y';
	// перенос: сессии в Redis или Memcache старого сервера здесь недоступны, сессии уходят в файлы
	$st = $s['session']['value']['handlers']['general']['type'] ?? ($s['session']['value']['type'] ?? '');
	if ($import && in_array($st, ['redis', 'memcache', 'memcached'], true)) {
		unset($s['session']);
		say("сессии: в файлах (было: $st старого сервера)");
	}
	settings_save($file, $s);
	$dbconn = "$root/bitrix/php_interface/dbconn.php";
	if (is_file($dbconn)) {
		$t = (string)file_get_contents($dbconn);
		$t = preg_replace('/(\$DBName\s*=\s*)(["\']).*?\2/', '${1}"' . addslashes($db) . '"', $t);
		$t = preg_replace('/(\$DBLogin\s*=\s*)(["\']).*?\2/', '${1}"' . addslashes($dbUser) . '"', $t);
		$t = preg_replace('/(\$DBPassword\s*=\s*)(["\']).*?\2/', '${1}"' . addslashes($dbPass) . '"', $t);
		if ($import) {
			// временный каталог, кеш и защита сессий старого сервера: здесь этих путей и служб нет
			$n = 0;
			$t = preg_replace('/^[ \t]*define\(\s*["\'](BX_TEMPORARY_FILES_DIRECTORY|BX_CACHE_TYPE|BX_CACHE_SID|BX_MEMCACHE_HOST|BX_MEMCACHE_PORT|BX_SECURITY_SESSION_MEMCACHE_HOST|BX_SECURITY_SESSION_MEMCACHE_PORT|BX_SECURITY_SESSION_VIRTUAL)["\'].*\R?/m', '', $t, -1, $n);
			$t = preg_replace('/(\$DBHost\s*=\s*)(["\']).*?\2/', '${1}"localhost"', $t);
			if ($n) {
				say("dbconn.php: убрано настроек старого сервера: $n");
			}
		}
		file_put_contents($dbconn, $t);
	}
	say('база: своя (' . $db . ')');

	$_SERVER['DOCUMENT_ROOT'] = $root;
	$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
	define('NO_KEEP_STATISTIC', true);
	define('NOT_CHECK_PERMISSIONS', true);
	define('BX_CRONTAB', true);
	require "$root/bitrix/modules/main/include/prolog_before.php";
	say_flush();
	global $DB;
	// домен в настройках сайтов
	$oldQ = $DB->ForSql($old);
	$newQ = $DB->ForSql($domain);
	$DB->Query("UPDATE b_lang SET SERVER_NAME = '$newQ' WHERE SERVER_NAME = '$oldQ'");
	$DB->Query("UPDATE b_lang_domain SET DOMAIN = '$newQ' WHERE DOMAIN = '$oldQ'");
	if (COption::GetOptionString('main', 'server_name') === $old) {
		COption::SetOptionString('main', 'server_name', $domain);
	}
	// домены композита: иначе копия не кеширует страницы под своим именем
	if (class_exists('\Bitrix\Main\Composite\Helper')) {
		$o = \Bitrix\Main\Composite\Helper::getOptions();
		if (!empty($o['DOMAINS']) && is_array($o['DOMAINS'])) {
			$dom = [];
			foreach ($o['DOMAINS'] as $k => $v) {
				$v = str_replace($old, $domain, $v);
				$dom[$v] = $v;
			}
			\Bitrix\Main\Composite\Helper::setOptions(['DOMAINS' => $dom]);
		}
	}
	echo "  домен в настройках сайтов: $domain\n";
	// перенос: настройки push в базе перекрывают блок pull в .settings.php, а указывают на push старого сервера
	if ($import && \Bitrix\Main\ModuleManager::isModuleInstalled('pull')) {
		foreach (['path_to_listener', 'path_to_listener_secure', 'path_to_modern_listener', 'path_to_modern_listener_secure',
			'path_to_mobile_listener', 'path_to_mobile_listener_secure', 'path_to_websocket', 'path_to_websocket_secure',
			'path_to_publish', 'path_to_publish_web', 'path_to_publish_web_secure', 'nginx_version', 'nginx_command_per_hit',
			'nginx', 'nginx_headers', 'push', 'websocket', 'signature_key', 'signature_algo'] as $k) {
			COption::RemoveOption('pull', $k);
		}
		echo "  push: настройки старого сервера убраны\n";
	}
	// поиск: индекс OpenSearch принадлежит оригиналу, таблица Sphinx тоже: копия переходит на встроенный.
	// При переносе так же с Elasticsearch старого сервера.
	$eng = CModule::IncludeModule('search') ? COption::GetOptionString('search', 'full_text_engine') : '';
	// '' и 'bitrix' (полнотекстовый Битрикса), 'mysql' — встроенные, внешние только эти
	if (in_array($eng, ['opensearch', 'sphinx'], true) || ($import && in_array($eng, ['elastic', 'elasticsearch'], true))) {
		echo "  поиск: был $eng, перехожу на встроенный и переиндексирую (на большом сайте это долго)\n";
		COption::SetOptionString('search', 'full_text_engine', '');
		$NS = [];
		do {
			$NS = CSearch::ReIndexAll(true, 60, $NS);
		} while (is_array($NS));
		echo "  поиск: встроенный, переиндексировано $NS объектов\n";
	}
	echo "ok\n";
	exit(0);
}

// cache-off: сайт возвращается к кешу в файлах (чужое хранилище, не Redis, не трогаем)
if ($cmd === 'cache-off') {
	if (cache_is_redis($s)) {
		unset($s['cache']);
		settings_save($file, $s);
	} elseif (isset($s['cache'])) {
		echo "  у сайта своё хранилище кеша, не Redis: его не трогаю\n";
	}
	echo "ok\n";
	exit(0);
}

// cache-redis: кеш сайта в Redis под кеш
if ($cmd === 'cache-redis') {
	if (!cache_redis($s, $domain)) {
		echo "нет Redis под кеш (/run/redis-cache/redis.sock) или расширения redis в этой версии PHP\n";
		exit(1);
	}
	settings_save($file, $s);
	echo "ok\n";
	exit(0);
}

// search-set: движок поиска из BXENGINE и полная переиндексация; search-reindex: только переиндексация
// (BXQUICK=1 — только изменения); search-status: сколько чего в индексе
if (in_array($cmd, ['search-set', 'search-reindex', 'search-status'], true)) {
	$_SERVER['DOCUMENT_ROOT'] = $root;
	$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
	define('NO_KEEP_STATISTIC', true);
	define('NOT_CHECK_PERMISSIONS', true);
	define('BX_CRONTAB', true);
	require "$root/bitrix/modules/main/include/prolog_before.php";
	if (!CModule::IncludeModule('search')) {
		echo "модуль поиска не установлен\n";
		exit(1);
	}
	if ($cmd === 'search-status') {
		$rs = $DB->Query('SELECT MODULE_ID, COUNT(*) C FROM b_search_content GROUP BY MODULE_ID ORDER BY C DESC');
		$total = 0;
		$list = [];
		while ($r = $rs->Fetch()) {
			$total += $r['C'];
			$list[] = $r['MODULE_ID'] . ' ' . $r['C'];
		}
		echo "  В индексе:     $total", $list ? ' (' . implode(', ', array_slice($list, 0, 6)) . ')' : '', "\n";
		echo "ok\n";
		exit(0);
	}
	$engine = (string)getenv('BXENGINE');
	// полнотекстовый индекс базы строится с нуля: старый мог быть собран, когда база пропускала короткие слова
	$fti_drop = function () use ($DB) {
		if ($DB->Query("SHOW INDEX FROM b_search_content_text WHERE Key_name='fti'")->Fetch()) {
			$DB->Query('ALTER TABLE b_search_content_text DROP INDEX fti');
		}
	};
	if ($cmd === 'search-reindex' && getenv('BXQUICK') !== '1' && COption::GetOptionString('search', 'full_text_engine') === 'mysql') {
		$fti_drop();
		(new CSearchMysql())->connect(true);
	}
	if ($cmd === 'search-set') {
		$err = function () use ($APPLICATION) {
			$e = $APPLICATION->GetException();
			return $e ? strip_tags($e->GetString()) : '?';
		};
		if ($engine === 'opensearch') {
			if (!class_exists('CSearchOpenSearch')) {
				echo "эта версия модуля поиска не умеет OpenSearch, обновите Битрикс\n";
				exit(1);
			}
			// пароль хранится в CPasswordStorage; класс лежит в файле бэкапа и в командной строке сам не подключается
			require_once "$root/bitrix/modules/main/classes/general/backup.php";
			$url = (string)getenv('BXOSURL');
			$user = (string)getenv('BXOSUSER');
			$pass = (string)getenv('BXOSPASS');
			$e = new CSearchOpenSearch(['connection' => $url, 'user' => $user, 'password' => $pass, 'index_name' => $user]);
			if (!$e->connect(true)) {
				echo 'OpenSearch не принял подключение: ', $err(), "\n";
				exit(1);
			}
			if (getenv('BXOSCONNECT') === '1') {
				exit(0);
			}
			COption::SetOptionString('search', 'opensearch_connection', $url);
			COption::SetOptionString('search', 'opensearch_user', $user);
			COption::SetOptionString('search', 'opensearch_index', $user);
			CPasswordStorage::Set('search@opensearch_password', $pass);
		} elseif ($engine === 'sphinx') {
			$addr = (string)getenv('BXSPHINX');
			$table = (string)getenv('BXSPHINXTABLE');
			// та же проверка, что при сохранении настроек в админке
			if (!(new CSearchSphinx(['connection' => $addr, 'index_name' => $table]))->connect(true)) {
				echo 'Битрикс не принял Sphinx: ', $err(), "\n";
				exit(1);
			}
			COption::SetOptionString('search', 'sphinx_connection', $addr);
			COption::SetOptionString('search', 'sphinx_index_name', $table);
		} elseif ($engine === 'mysql') {
			$fti_drop();
			if (!(new CSearchMysql())->connect(true)) {
				echo 'база не создала полнотекстовый индекс: ', $err(), "\n";
				exit(1);
			}
		} elseif ($engine !== 'bitrix') {
			echo "неизвестный поиск: $engine\n";
			exit(1);
		}
		COption::SetOptionString('search', 'full_text_engine', $engine);
		// OpenSearch пополняется через очередь: иначе, пока он не работает, сайт не сохраняет материалы
		if ($engine === 'opensearch') {
			COption::SetOptionString('search', 'full_text_delay_index', 'Y');
		} else {
			COption::RemoveOption('search', 'full_text_delay_index');
		}
	}
	// сама переиндексация идёт без очереди, как в админке
	CPageOption::SetOptionString('search', 'full_text_delay_index', 'N');
	$quick = $cmd === 'search-reindex' && getenv('BXQUICK') === '1';
	$t = microtime(true);
	$NS = [];
	try {
		do {
			$NS = CSearch::ReIndexAll(!$quick, 20, $NS);
			if (is_array($NS)) {
				printf("  проиндексировано: %d, модуль %s, %d с\n", $NS['CNT'] ?? 0, $NS['MODULE'] ?? '', microtime(true) - $t);
			}
		} while (is_array($NS));
	} catch (Throwable $e) {
		echo 'переиндексация упала: ', $e->getMessage(), "\n";
		exit(1);
	}
	if (!$quick) {
		CAdminNotify::DeleteByTag('SEARCH_REINDEX');
	}
	printf("  %s: %d за %.0f с\n", $quick ? 'обновлено в индексе' : 'проиндексировано', (int)$NS, microtime(true) - $t);
	echo "ok\n";
	exit(0);
}

// dboptimize: проверка, оптимизация и анализ таблиц, как «Оптимизация БД» в админке (repair_db.php).
// Запускает ночное обслуживание раз в месяц. BXDBFREE — свободное место у базы в байтах: InnoDB
// перестраивает таблицу копией, и таблицу больше трети свободного места пропускаем.
if ($cmd === 'dboptimize') {
	$_SERVER['DOCUMENT_ROOT'] = $root;
	$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
	define('NO_KEEP_STATISTIC', true);
	define('NOT_CHECK_PERMISSIONS', true);
	define('BX_CRONTAB', true);
	define('NO_AGENT_CHECK', true);
	require "$root/bitrix/modules/main/include/prolog_before.php";
	@set_time_limit(0);
	global $DB;
	$free = (float)getenv('BXDBFREE');
	$t = microtime(true);
	$done = 0;
	$skip = [];
	$bad = [];
	$rs = $DB->Query('SHOW TABLE STATUS', true);
	while ($rs && ($tb = $rs->Fetch())) {
		if (empty($tb['Engine'])) {
			continue; // представление, не таблица
		}
		$name = str_replace('`', '', $tb['Name']);
		if ($free > 0 && ((float)$tb['Data_length'] + (float)$tb['Index_length']) * 3 > $free) {
			$skip[] = $name;
			continue;
		}
		$st = $DB->Query('CHECK TABLE `' . $name . '`', true);
		$row = $st ? $st->Fetch() : false;
		if (!$row || in_array($row['Msg_type'], ['error', 'warning'], true)) {
			$bad[] = $name;
			continue;
		}
		$DB->Query('OPTIMIZE TABLE `' . $name . '`', true);
		$DB->Query('ANALYZE TABLE `' . $name . '`', true);
		$done++;
	}
	if (!$bad) {
		COption::SetOptionInt('main', 'LAST_DB_OPTIMIZATION_TIME', time());
	}
	printf("  таблиц оптимизировано: %d за %.0f с\n", $done, microtime(true) - $t);
	if ($skip) {
		echo '  пропущены, мало места на диске: ', implode(', ', $skip), "\n";
	}
	if ($bad) {
		echo '  с ошибками проверки (не трогал): ', implode(', ', $bad), "\n";
	}
	echo "ok\n";
	exit(0);
}

// update [check]: обновления модулей и языков с сервера обновлений Битрикса, как кнопка в админке.
// Тот же клиент CUpdateClient, что у мастера установки и у консольной команды update:modules,
// только без Symfony Console. Печатает ход по строке на пачку, последняя строка «ok».
if ($cmd === 'update') {
	$_SERVER['DOCUMENT_ROOT'] = $root;
	$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
	define('NO_KEEP_STATISTIC', true);
	define('NOT_CHECK_PERMISSIONS', true);
	define('BX_CRONTAB', true);
	define('BX_NO_ACCELERATOR_RESET', true);
	define('STOP_STATISTICS', true);
	define('NO_AGENT_CHECK', true);
	define('DisableEventsCheck', true);
	require "$root/bitrix/modules/main/include/prolog_before.php";
	@session_destroy();
	require_once "$root/bitrix/modules/main/classes/general/update_client.php";
	@set_time_limit(0);
	$checkOnly = ($argv[2] ?? '') === 'check';
	$stable = COption::GetOptionString('main', 'stable_versions_only', 'Y') === 'Y';
	$line = function (string $s): void { echo $s, "\n"; @ob_flush(); flush(); };
	$names = function (array $items): string {
		$m = [];
		foreach ($items as $d) {
			$m[] = $d['@']['NAME'] . (!empty($d['@']['VALUE']) ? ' (' . $d['@']['VALUE'] . ')' : '');
		}
		return implode(', ', $m);
	};

	// список; система обновлений сама может потребовать обновиться или перерегистрироваться
	$list = [];
	for ($i = 0; $i < 5; $i++) {
		$err = '';
		$list = CUpdateClient::GetUpdatesList($err, false, $stable);
		if ($err !== '') {
			$line('ошибка сервера обновлений: ' . trim(strip_tags($err)));
			exit(1);
		}
		foreach ($list['ERROR'] ?? [] as $e) {
			$t = $e['@']['TYPE'] ?? '';
			if ($t === 'RESERVED_KEY') {
				$line('лицензионный ключ не активирован: обновления недоступны');
				exit(1);
			}
			if ($t !== 'NEW_UPDATE_SYSTEM') {
				$line("ошибка сервера обновлений: [$t] " . trim(strip_tags($e['#'] ?? '')));
				exit(1);
			}
		}
		if (($list['REPAIR'][0]['@']['TYPE'] ?? '') === 'include') {
			$err = '';
			if (!CUpdateClient::RegisterVersion($err, false, $stable)) {
				$line('регистрация версии не прошла: ' . trim(strip_tags($err)));
				exit(1);
			}
			continue;
		}
		if (isset($list['UPDATE_SYSTEM']) && !$checkOnly) {
			$err = '';
			if (!CUpdateClient::UpdateUpdate($err, false, $stable)) {
				$line('обновление системы обновлений не прошло: ' . trim(strip_tags($err)));
				exit(1);
			}
			$line('система обновлений обновлена');
			continue;
		}
		break;
	}
	$modules = [];
	foreach ($list['MODULES'][0]['#']['MODULE'] ?? [] as $m) {
		if (!empty($m['#']['VERSION'])) {
			$modules[] = $m['@']['ID'];
		}
	}
	$langs = [];
	foreach ($list['LANGS'][0]['#']['INST'][0]['#']['LANG'] ?? [] as $l) {
		$langs[] = $l['@']['ID'];
	}
	$line('модулей с обновлениями: ' . count($modules) . (count($modules) ? ' (' . implode(', ', $modules) . ')' : ''));
	$line('языков с обновлениями: ' . count($langs));
	if ($checkOnly) {
		echo "ok\n";
		exit(0);
	}

	// модули: пачками, пока сервер не ответит «больше нечего» (F)
	$n = 0;
	$guard = 0;
	while ($modules && ++$guard < 5000) {
		$err = '';
		$r = CUpdateClient::LoadModulesUpdates($err, $desc, false, $stable, $modules);
		if ($r === 'F') {
			break;
		}
		if ($r === 'E') {
			$line('загрузка обновлений не прошла: ' . trim(strip_tags($err ?: '[CL02] Cannot extract files from archive.')));
			exit(1);
		}
		if ($r === 'S' && isset($desc['DATA']['#']['ITEM'])) {
			$line('ставлю: ' . $names($desc['DATA']['#']['ITEM']));
		}
		$err = '';
		if (CUpdateClient::LoadModulesUpdates($err, $desc, false, $stable, $modules) === 'E') {
			$line('загрузка обновлений не прошла: ' . trim(strip_tags($err)));
			exit(1);
		}
		$dir = '';
		if (!CUpdateClient::UnGzipArchive($dir, $err) || !CUpdateClient::CheckUpdatability($dir, $err)) {
			$line('архив обновлений не распаковался или его нельзя применить: ' . trim(strip_tags($err)));
			exit(1);
		}
		if (!CUpdateClient::UpdateStepModules($dir, $err)) {
			$line('установка обновления не прошла: ' . trim(strip_tags($err)));
			exit(1);
		}
		$items = $desc['DATA']['#']['ITEM'] ?? [];
		if (method_exists('CUpdateClient', 'logUpdates')) {
			CUpdateClient::logUpdates($items);
		}
		if (method_exists('CUpdateClient', 'finalizeModuleUpdate')) {
			CUpdateClient::finalizeModuleUpdate($items);
		}
		COption::SetOptionString('main', 'update_system_update_time', time());
		$n += count($items);
		$line("поставлено обновлений: $n");
	}

	// языки
	while ($langs) {
		$err = '';
		$r = CUpdateClient::LoadLangsUpdates($err, $desc, false, $stable, $langs);
		if ($r === 'F') {
			break;
		}
		if ($r === 'E') {
			$line('загрузка языковых обновлений не прошла: ' . trim(strip_tags($err)));
			exit(1);
		}
		$err = '';
		if (CUpdateClient::LoadLangsUpdates($err, $desc, false, $stable, $langs) === 'E') {
			$line('загрузка языковых обновлений не прошла: ' . trim(strip_tags($err)));
			exit(1);
		}
		$dir = '';
		if (!CUpdateClient::UnGzipArchive($dir, $err)) {
			$line('языковой архив не распаковался: ' . trim(strip_tags($err)));
			exit(1);
		}
		if (isset($desc['DATA']['#']['NOUPDATES'])) {
			CUpdateClient::ClearUpdateFolder($root . '/bitrix/updates/' . $dir);
			break;
		}
		if (!CUpdateClient::UpdateStepLangs($dir, $err)) {
			$line('языковое обновление не прошло: ' . trim(strip_tags($err)));
			exit(1);
		}
		$done = [];
		foreach ($desc['DATA']['#']['ITEM'] ?? [] as $it) {
			$done[$it['@']['ID']] = $it['@']['NAME'];
		}
		if (method_exists('CUpdateClient', 'finalizeLanguageUpdate')) {
			CUpdateClient::finalizeLanguageUpdate($done);
		}
		$line('языки обновлены: ' . implode(', ', array_keys($done)));
	}
	BXClearCache(true);
	echo "ok\n";
	exit(0);
}

if ($cmd !== 'finish') {
	fwrite(STDERR, "команды: finish, update, pull-off, dbfix, cache-off, cache-redis, search-on, search-off, dboptimize\n");
	exit(1);
}

// 1. .settings.php: кеш (Redis или файлы, как выбрано у сайта), push-сервер. Сессии не трогаем, они остаются в файлах.
if (getenv('BXCACHE') === 'files') {
	if (cache_is_redis($s)) {
		unset($s['cache']);
	}
	say('кеш: в файлах');
} elseif (cache_redis($s, $domain)) {
	say('кеш: Redis');
}
if (getenv('BXPUSH') === 'y') {
	$cfg = json_decode((string)file_get_contents('/etc/push-server/push-server-sub-8010.json'), true);
	$key = $cfg['security']['key'] ?? '';
	if ($key === '') {
		fwrite(STDERR, "не прочитан ключ push-сервера\n");
		exit(1);
	}
	$s['pull'] = ['value' => [
		'path_to_listener' => 'http://#DOMAIN#/bitrix/sub/',
		'path_to_listener_secure' => 'https://#DOMAIN#/bitrix/sub/',
		'path_to_modern_listener' => 'http://#DOMAIN#/bitrix/sub/',
		'path_to_modern_listener_secure' => 'https://#DOMAIN#/bitrix/sub/',
		'path_to_mobile_listener' => 'http://#DOMAIN#/bitrix/sub/',
		// порт явно: «Проверка системы» у https-адреса без порта проверяет 80
		'path_to_mobile_listener_secure' => 'https://#DOMAIN#:443/bitrix/sub/',
		'path_to_websocket' => 'ws://#DOMAIN#/bitrix/subws/',
		'path_to_websocket_secure' => 'wss://#DOMAIN#/bitrix/subws/',
		'path_to_publish' => 'http://127.0.0.1:8895/bitrix/pub/',
		'path_to_publish_web' => 'http://#DOMAIN#/bitrix/rest/',
		'path_to_publish_web_secure' => 'https://#DOMAIN#/bitrix/rest/',
		'nginx_version' => '4',
		'nginx_command_per_hit' => '100',
		'nginx' => 'Y',
		'nginx_headers' => 'N',
		'push' => 'Y',
		'websocket' => 'Y',
		'signature_key' => $key,
		'signature_algo' => 'sha1',
		'guest' => 'N',
	], 'readonly' => false];
	say('push-сервер: подключён');
}
settings_save($file, $s);

// 2. дальше нужен сам Битрикс (агентов на cron переводит luckybx: опция сайта cron)
$_SERVER['DOCUMENT_ROOT'] = $root;
$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $domain;
define('NO_KEEP_STATISTIC', true);
define('NOT_CHECK_PERMISSIONS', true);
define('BX_NO_ACCELERATOR_RESET', true);
require "$root/bitrix/modules/main/include/prolog_before.php";
say_flush();

// быстрая отдача файлов через nginx; продление сессии на каждом хите не нужно, когда есть push
COption::SetOptionString('main', 'bx_fast_download', 'Y');
say('быстрая отдача файлов: включена');
if (getenv('BXPUSH') === 'y') {
	COption::SetOptionString('main', 'session_expand', 'N');
	// «Проверка системы» берёт адрес push для мобильных из базы, без него подставляет порт 8894 от BitrixVM
	if (\Bitrix\Main\ModuleManager::isModuleInstalled('pull')) {
		foreach ($s['pull']['value'] as $k => $v) {
			if (strpos($k, 'path_to_') === 0 && strpos($k, 'path_to_publish') !== 0) COption::SetOptionString('pull', $k, $v);
		}
	}
}
// check_agents должен оставаться Y, иначе ядро не запускает агентов вовсе
if (COption::GetOptionString('main', 'check_agents', 'Y') !== 'Y') {
	COption::RemoveOption('main', 'check_agents');
	say('опция check_agents возвращена в Y');
}

// морфология и быстрый поиск (кеш частот): без них панель производительности ругается на модуль поиска.
// Морфология меняет сам индекс, поэтому после включения полная переиндексация, как просит Битрикс.
if (CModule::IncludeModule('search')
	&& (COption::GetOptionString('search', 'use_stemming') !== 'Y' || COption::GetOptionString('search', 'use_tf_cache') !== 'Y')) {
	COption::SetOptionString('search', 'use_stemming', 'Y');
	COption::SetOptionString('search', 'use_tf_cache', 'Y');
	$t = microtime(true);
	$NS = [];
	try {
		do {
			$NS = CSearch::ReIndexAll(true, 60, $NS);
		} while (is_array($NS));
		CAdminNotify::DeleteByTag('SEARCH_REINDEX');
		say(sprintf('поиск: морфология и быстрый поиск включены, переиндексировано %d объектов за %.0f с', (int)$NS, microtime(true) - $t));
	} catch (Throwable $e) {
		say('поиск: морфология включена, но переиндексация упала (' . $e->getMessage() . '), запустите её в админке');
	}
}

// правило /rest/: мастера решений его затирают, и в админке падает JS
if (\Bitrix\Main\ModuleManager::isModuleInstalled('rest')) {
	$site = \CSite::GetDefSite();
	if (!\Bitrix\Main\UrlRewriter::getList($site, ['CONDITION' => '#^/rest/#'])) {
		\Bitrix\Main\UrlRewriter::add($site, ['CONDITION' => '#^/rest/#', 'RULE' => '', 'PATH' => '/bitrix/services/rest/index.php']);
		say('правило /rest/ в urlrewrite.php: возвращено');
	}
}

// администратор не должен быть помечен как внешний пользователь (бот): с такой пометкой войти нельзя
$u = \Bitrix\Main\UserTable::getList(['filter' => ['=ID' => 1], 'select' => ['ID', 'LOGIN', 'EXTERNAL_AUTH_ID']])->fetch();
if ($u && $u['EXTERNAL_AUTH_ID'] === 'bot') {
	// Так бывает на BitrixVM: cron работает во время мастера, и чат-бот модуля звонков регистрируется
	// раньше администратора, заняв его запись. Войти под администратором нельзя. Снимаем пометку,
	// а запись бота убираем: модуль зарегистрирует бота заново уже отдельным пользователем.
	global $DB;
	$bot = $DB->Query("SHOW TABLES LIKE 'b_im_bot'")->Fetch() ? $DB->Query('SELECT CODE FROM b_im_bot WHERE BOT_ID = 1')->Fetch() : false;
	$DB->Query("UPDATE b_user SET EXTERNAL_AUTH_ID = NULL WHERE ID = 1 AND EXTERNAL_AUTH_ID = 'bot'");
	if ($bot) {
		$DB->Query('DELETE FROM b_im_bot WHERE BOT_ID = 1');
	}
	\Bitrix\Main\Application::getInstance()->getManagedCache()->cleanAll();
	BXClearCache(true);
	say('пользователь 1 (' . $u['LOGIN'] . ') был помечен как бот' . ($bot ? ' (запись занял чат-бот ' . $bot['CODE'] . ')' : '') . ': исправлено, вход работает');
}

say_flush();
echo "ok\n";
