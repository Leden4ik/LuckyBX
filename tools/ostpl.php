<?php
// Шаблон индекса OpenSearch для сайта: поля берутся из шаблона Битрикса, добавляются свои правила разбора текста.
// php ostpl.php СИНОНИМЫ ЛИШНИЕ_СЛОВА < ответ /_index_template/ИМЯ* : в строке имя шаблона, табуляция, наш шаблон
$in = json_decode(stream_get_contents(STDIN), true);
$lines = fn($f) => is_file($f) ? array_values(array_filter(array_map('trim', file($f)))) : [];
$synonyms = $lines($argv[1] ?? '');
$stop = $lines($argv[2] ?? '');

// е и ё не различаются, русская и английская буквы на одной клавише для поиска одна и та же
$map = ['ё => е', 'Ё => е', ': => ' . '\\u0020'];
$en = 'qwertyuiopasdfghjklzxcvbnm';
$ru = mb_str_split('йцукенгшщзфывапролдячсмить');
foreach (str_split($en) as $i => $c) {
	$map[] = "$c => $ru[$i]";
	$map[] = strtoupper($c) . " => $ru[$i]";
}
$re = fn($p, $r) => ['type' => 'pattern_replace', 'pattern' => "(?iu)$p", 'replacement' => $r];
$char = [
	// GA-B509 и GAB509, 5W-40 и 5W40, iPhone15 и iPhone 15, 205/55 R16 и 205/55R16
	'lbx_1' => $re('([a-zа-яё]+\d*)-([a-zа-яё]*\d)', '$1$2'),
	'lbx_2' => $re('(\d+[a-zа-яё])-(\d)', '$1$2'),
	'lbx_3' => $re('([a-zа-яё]{4,})(\d)', '$1 $2'),
	'lbx_4' => $re('(\d{3})/(\d{2}) ?[rкр](\d{2})', '$1 $2 r$3'),
	// 160x200 и 160х200 (русская буква), G-Shock и GShock, Wi-Fi и WiFi
	'lbx_5' => $re('(\d) ?[xх×] ?(\d)', '$1x$2'),
	'lbx_6' => $re('\b([a-z]|wi|hi)-([a-z]{2,})', '$1$2'),
	'lbx_keys' => ['type' => 'mapping', 'mappings' => $map],
];
$filter = [
	'lbx_stem' => ['type' => 'stemmer', 'language' => 'russian'],
	// часть слова: начало и конец, у артикулов ещё и середина
	'lbx_begin' => ['type' => 'edge_ngram', 'min_gram' => 3, 'max_gram' => 15],
	'lbx_code' => ['type' => 'predicate_token_filter', 'script' => ['source' =>
		'for (int i = 0; i < token.term.length(); i++) { if (Character.isDigit(token.term.charAt(i))) { return true; } } return false;']],
	'lbx_any' => ['type' => 'ngram', 'min_gram' => 3, 'max_gram' => 10],
	'lbx_index' => ['type' => 'multiplexer', 'filters' => ['lbx_stem', 'lbx_begin', 'reverse, lbx_begin, reverse', 'lbx_code, lbx_any']],
	'lbx_query' => ['type' => 'multiplexer', 'filters' => ['lbx_stem']],
];
$chain = ['lowercase'];
if ($stop) {
	// список проходит через ту же замену букв, что и текст
	$norm = fn($w) => strtr(mb_strtolower($w), ['ё' => 'е'] + array_combine(str_split($en), $ru));
	$filter['lbx_stop'] = ['type' => 'stop', 'stopwords' => array_map($norm, $stop)];
	$chain[] = 'lbx_stop';
}
if ($synonyms) {
	$filter['lbx_syn'] = ['type' => 'synonym', 'lenient' => true, 'synonyms' => $synonyms];
	$chain[] = 'lbx_syn';
}
$an = fn($last) => ['type' => 'custom', 'tokenizer' => 'standard', 'char_filter' => array_keys($char), 'filter' => [...$chain, $last]];
foreach ($in['index_templates'] ?? [] as $row) {
	$tpl = $row['index_template'];
	if (!isset($tpl['template']['mappings']['properties']['body'])) {
		fwrite(STDERR, "шаблон Битрикса не похож на ожидаемый: {$row['name']}\n");
		continue;
	}
	$set = $tpl['template']['settings'] ?? [];
	$set['index']['max_ngram_diff'] = 10;
	$set['index']['number_of_replicas'] = 0;
	$set['analysis'] = ['char_filter' => $char, 'filter' => $filter, 'analyzer' => ['lbx_index' => $an('lbx_index'), 'lbx_search' => $an('lbx_query')]];
	$tpl['template']['settings'] = $set;
	$tpl['template']['mappings']['properties']['body']['analyzer'] = 'lbx_index';
	$tpl['template']['mappings']['properties']['body']['search_analyzer'] = 'lbx_search';
	// {} из ответа после разбора становится [], а OpenSearch ждёт объект
	foreach ($tpl['template']['mappings']['properties'] as &$p) {
		if (($p['properties'] ?? null) === []) {
			$p['properties'] = new stdClass();
		}
	}
	unset($p);
	unset($tpl['composed_of']);
	$tpl['priority'] = 100;
	echo $row['name'], "\t", json_encode($tpl, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES), "\n";
}
