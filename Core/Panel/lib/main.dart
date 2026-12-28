import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

import 'configured_ports.dart';

const fields = <String, Map<String, String>>{
  'RoVS': {
    'url': 'Адрес API ядра',
    'token': 'API-токен',
    'host': 'Публичный хост',
    'port': 'Публичный порт сервера (для конфигов)',
    'hashes': 'Хеши звонков (если нужны)',
    'caPem': 'CA в формате PEM (для частного сертификата)',
  },
  'CSQTTR': {
    'url': 'Адрес API ядра',
    'token': 'API-токен',
    'host': 'Публичный хост',
    'port': 'Публичный порт сервера (для конфигов)',
    'hashes': 'Хеши звонков (если нужны)',
    'caPem': 'CA в формате PEM (для частного сертификата)',
  },
  'ToTS': {
    'url': 'Адрес ToTS Management API',
    'token': 'Admin token',
    'provider': 'Провайдер',
    'providerData': 'Параметры провайдера (JSON)',
  },
  'Jorey': {
    'url': 'Адрес Jorey Management API',
    'token': 'Admin token Jorey',
    'wss': 'IP:порт WSS',
    'https': 'IP:порт HTTPS',
    'tlsName': 'DNS-имя в TLS-сертификате',
    'caPem': 'CA в формате PEM',
  },
};

const installableCores = ['RoVS', 'ToTS', 'MRTT', 'Jorey', 'CSQTTR'];

const externalCores = {
  'CSQTT 2.1.9 / 2.5': 'https://github.com/Endlad2/swg-panel/releases/download/csqtt-2.1.9-4/server-linux-amd64',
  'WDTToR / WDTT': 'https://github.com/Endlad2/swg-panel/releases/download/wdtt-amurcanov-1.2.4-3/server-linux-amd64',
  'MDTT / MRTT': 'https://github.com/Endlad2/MRTT/releases/download/v1.5.5/server-linux-amd64',
};

enum PanelSeason {
  classic('default', 'Классическая', Color(0xff9faeff), Color(0xff101933)),
  christmas('christmas', 'Новогодняя', Color(0xff7ceda6), Color(0xff10241b)),
  halloween('halloween', 'Хэллоуин', Color(0xffffbb73), Color(0xff2b142b));

  const PanelSeason(this.folder, this.label, this.accent, this.surface);
  final String folder;
  final String label;
  final Color accent;
  final Color surface;

  String artwork(String file) => '/themes/$folder/$file';
}

void main() => runApp(const PanelApp());

class PanelApp extends StatefulWidget {
  const PanelApp({super.key});

  @override
  State<PanelApp> createState() => _PanelAppState();
}

class _PanelAppState extends State<PanelApp> {
  late PanelSeason season = PanelSeason.values.firstWhere(
    (value) => value.folder == web.window.localStorage.getItem('lalune-theme'),
    orElse: () => PanelSeason.classic,
  );

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: season.accent,
      brightness: Brightness.dark,
      surface: season.surface,
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'LaLune Panel',
      theme: ThemeData(
        colorScheme: scheme,
        scaffoldBackgroundColor: Colors.transparent,
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.transparent,
          elevation: 0,
        ),
        cardTheme: CardThemeData(
          color: season.surface.withValues(alpha: .72),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: Color(0x38ffffff)),
          ),
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: season.surface.withValues(alpha: .95),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: Colors.white.withValues(alpha: .06),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: const BorderSide(color: Color(0x45ffffff)),
          ),
        ),
      ),
      builder:
          (context, child) => DecoratedBox(
            decoration: BoxDecoration(
              color: season.surface,
              image: DecorationImage(
                image: NetworkImage(season.artwork('background.webp')),
                fit: BoxFit.cover,
                colorFilter: ColorFilter.mode(
                  season.surface.withValues(alpha: .22),
                  BlendMode.srcOver,
                ),
              ),
            ),
            child: child,
          ),
      home: Panel(
        season: season,
        onTheme: (next) {
          web.window.localStorage.setItem('lalune-theme', next.folder);
          setState(() => season = next);
        },
      ),
    );
  }
}

typedef Record = Map<String, dynamic>;

class Panel extends StatefulWidget {
  const Panel({super.key, required this.season, required this.onTheme});
  final PanelSeason season;
  final ValueChanged<PanelSeason> onTheme;
  @override
  State<Panel> createState() => _PanelState();
}

class _PanelState extends State<Panel> {
  final token = TextEditingController();
  final username = TextEditingController(text: 'admin');
  final secret = TextEditingController();
  bool passwordMode = false;
  String? editingProtocol;
  bool creatingClient = false;
  final http.Client client = http.Client();
  String? session;
  String? error;
  bool busy = false;
  int tab = 0;
  List<Record> configs = [];
  List<Record> groups = [];
  Record settings = {};
  Record metrics = {};
  Record online = {};
  Record coreJob = {};
  List<Record> presets = [];
  String logText = '';
  String terminalUrl = '';
  bool polling = false;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    unawaited(bootstrap());
  }

  @override
  void dispose() {
    timer?.cancel();
    client.close();
    token.dispose();
    username.dispose();
    secret.dispose();
    super.dispose();
  }

  Future<void> bootstrap() async {
    try {
      final mode = await api('auth/mode');
      if (mounted) setState(() => passwordMode = mode['password'] == true);
      await refresh();
    } catch (_) {}
  }

  Future<void> signIn() async {
    if (passwordMode) {
      await api(
        'auth/login',
        method: 'POST',
        body: {'username': username.text.trim(), 'password': secret.text},
      );
      secret.clear();
    }
    await refresh();
  }

  Future<void> signOut() async {
    if (passwordMode) await api('auth/logout', method: 'POST', body: {});
    timer?.cancel();
    timer = null;
    if (mounted)
      setState(() {
        session = null;
        editingProtocol = null;
        creatingClient = false;
      });
  }

  Future<Record> api(String path, {String method = 'GET', Record? body}) async {
    final request = http.Request(method, Uri.base.resolve('/api/$path'));
    final auth = session ?? token.text.trim();
    if (auth.isNotEmpty) request.headers['Authorization'] = 'Bearer $auth';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.bodyBytes = utf8.encode(jsonEncode(body));
    }
    final response = await http.Response.fromStream(
      await client.send(request),
    ).timeout(const Duration(minutes: 2));
    final result = jsonDecode(utf8.decode(response.bodyBytes)) as Record;
    if (response.statusCode >= 400) {
      throw StateError(
        result['error']?.toString() ?? 'HTTP ${response.statusCode}',
      );
    }
    return result;
  }

  Future<void> run(Future<void> Function() task) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await task();
    } catch (e) {
      if (mounted)
        setState(
          () => error = e is StateError ? e.message : 'Панель недоступна',
        );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> refresh() async {
    final results = await Future.wait([
      api('configs'),
      api('groups'),
      api('settings'),
    ]);
    if (!mounted) return;
    setState(() {
      session ??= token.text.trim();
      configs = List<Record>.from(results[0]['configs'] as List);
      groups = List<Record>.from(results[1]['groups'] as List);
      settings = results[2];
    });
    token.clear();
    timer ??= Timer.periodic(const Duration(seconds: 3), (_) => poll());
    unawaited(poll());
  }

  Future<void> poll() async {
    if (session == null ||
        polling ||
        (tab != 0 && tab != 1 && tab != 2 && tab != 3 && tab != 4))
      return;
    polling = true;
    final selected = tab;
    try {
      final result = await api(switch (selected) {
        0 => 'metrics',
        1 => 'online',
        2 => 'host/install',
        3 => 'logs',
        _ => 'terminal',
      });
      if (!mounted || session == null) return;
      final installationFinished =
          selected == 2 &&
          result['state'] == 'done' &&
          coreJob['state'] != 'done';
      setState(() {
        if (selected == 0) metrics = result;
        if (selected == 1) online = (result['active'] as Record?) ?? {};
        if (selected == 2) coreJob = result;
        if (installationFinished) {
          unawaited(
            api('settings')
                .then((settingsResult) {
                  if (mounted) setState(() => settings = settingsResult);
                })
                .catchError((Object _) {}),
          );
        }
        if (selected == 3) logText = result['text'] as String? ?? '';
        if (selected == 4) terminalUrl = result['url'] as String? ?? '';
      });
    } catch (_) {
      if (mounted && session != null) {
        setState(() {
          if (selected == 0) metrics = {};
          if (selected == 1) online = {};
        });
      }
    } finally {
      polling = false;
    }
  }

  Future<void> addGroup() async {
    final value = await showDialog<Record>(
      context: context,
      builder: (_) => const EditForm('Создать группу', {'name': 'Имя группы'}),
    );
    if (value != null && mounted) {
      await run(() async {
        await api('groups', method: 'POST', body: value);
        await refresh();
      });
    }
  }

  Future<void> addConfig() async {
    try {
      final response = await api('provider-presets');
      presets = List<Record>.from(response['presets'] as List);
    } catch (_) {
      presets = [];
    }
    if (!mounted) return;
    setState(() => creatingClient = true);
  }

  Future<void> submitClient(Record value) async {
    await run(() async {
      final created = await api('configs', method: 'POST', body: value);
      await refresh();
      if (mounted) {
        setState(() => creatingClient = false);
        await details(created);
      }
    });
  }

  Future<void> copy(String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Скопировано')));
    }
  }

  String expiration(Record record) {
    final expiry = (record['expiry'] as num).toInt();
    if (expiry == 0) return 'Бессрочно';
    final date = DateTime.fromMillisecondsSinceEpoch(
      (expiry - 1) * 1000,
      isUtc: true,
    );
    return '${date.day.toString().padLeft(2, '0')}.${date.month.toString().padLeft(2, '0')}.${date.year}';
  }

  Widget configTile(Record record) => Card(
    child: ListTile(
      leading: const CircleAvatar(child: Icon(Icons.key, size: 18)),
      title: Text(record['name'] as String),
      subtitle: Text(
        [
          '${record['protocol']} · ${expiration(record)}',
          if (record['quota_bytes'] != null)
            'Лимит ${bytes(record['quota_bytes'])}',
          if (record['quota_reached'] == 1) 'Доступ приостановлен',
        ].join(' · '),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => details(record),
    ),
  );

  Future<void> editClient(Record record) async {
    final edits = await showDialog<Record>(
      context: context,
      builder:
          (_) => EditForm(
            'Настройки клиента',
            const {'name': 'Имя клиента'},
            initial: record,
            groups: groups,
            onlyGroup: true,
          ),
    );
    if (edits != null && mounted) {
      await run(() async {
        await api('configs/${record['id']}', method: 'PUT', body: edits);
        await refresh();
      });
    }
  }

  Future<void> details(Record record) {
    final publicUrl =
        Uri.base.resolve(record['subscription'] as String).toString();
    final link = record['link'] as String;
    final upstreamExpiry = record['upstream_expiry'];
    return showDialog<void>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: Text(record['name'] as String),
            content: SizedBox(
              width: 560,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${record['protocol']} · ${expiration(record)}'),
                    if (upstreamExpiry is String && upstreamExpiry.isNotEmpty)
                      Text('Срок на сервере ToTS — $upstreamExpiry'),
                    const SizedBox(height: 18),
                    Text(
                      'Ссылка управления подпиской',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    Row(
                      children: [
                        Expanded(child: SelectableText(publicUrl)),
                        IconButton(
                          onPressed: () => copy(publicUrl),
                          icon: const Icon(Icons.copy),
                          tooltip: 'Скопировать ссылку',
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Конфиг для подключения',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    SelectableText(link),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  editClient(record);
                },
                child: const Text('Настройки клиента'),
              ),

              TextButton(
                onPressed: () => copy(link),
                child: const Text('Скопировать конфиг'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Закрыть'),
              ),
            ],
          ),
    );
  }

  Widget clients() {
    final loose = configs.where((record) => record['group_id'] == null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              onPressed: busy ? null : addConfig,
              icon: const Icon(Icons.add),
              label: const Text('Создать конфиг'),
            ),
            OutlinedButton.icon(
              onPressed: busy ? null : addGroup,
              icon: const Icon(Icons.create_new_folder_outlined),
              label: const Text('Создать группу'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Text('Пользователей: ${configs.length}'),
        if (online.isNotEmpty)
          Text(
            online.entries
                .map(
                  (entry) =>
                      '${entry.key} онлайн: ${entry.value ?? 'нет данных'}',
                )
                .join(' · '),
          ),
        const SizedBox(height: 18),
        if (configs.isEmpty && groups.isEmpty)
          const Card(child: ListTile(title: Text('Клиентов пока нет'))),
        for (final group in groups)
          Card(
            child: ExpansionTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(group['name'] as String),
              children:
                  configs
                      .where((c) => c['group_id'] == group['id'])
                      .map(configTile)
                      .toList(),
            ),
          ),
        ...loose.map(configTile),
      ],
    );
  }

  String bytes(dynamic raw, {bool rate = false}) {
    if (raw is! num) return '—';
    var value = raw.toDouble();
    var unit = 0;
    const units = ['Б', 'КиБ', 'МиБ', 'ГиБ', 'ТиБ'];
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${value.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}${rate ? '/с' : ''}';
  }

  Widget dashboard() {
    final net = metrics['network'] as Record? ?? {};
    final swap = metrics['swap'] as Record? ?? {};
    final memory = metrics['memory'] as Record? ?? {};
    final disk = metrics['disk'] as Record? ?? {};
    String percentage(dynamic value) =>
        value is num ? '${value.toStringAsFixed(1)}%' : '—';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          metrics['scope'] == 'host'
              ? 'Состояние VPS'
              : 'Состояние среды панели',
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        metric(
          Icons.memory,
          'Процессор',
          'Система ${percentage(metrics['cpu'])} · процесс панели ${percentage(metrics['process_cpu'])}',
        ),
        metric(
          Icons.developer_board,
          'Оперативная память',
          '${bytes(memory['used'])} из ${bytes(memory['total'])} · панель ${bytes(metrics['process_memory'])}',
        ),
        metric(
          Icons.storage,
          'Диск',
          '${bytes(disk['used'])} из ${bytes(disk['total'])}',
        ),
        if ((swap['total'] as num? ?? 0) > 0)
          metric(
            Icons.swap_vert,
            'Подкачка',
            '${bytes(swap['used'])} из ${bytes(swap['total'])}',
          )
        else if (metrics['can_create_swap'] == true)
          OutlinedButton.icon(
            onPressed: busy ? null : createSwap,
            icon: const Icon(Icons.swap_vert),
            label: const Text('Создать файл подкачки'),
          ),
        metric(
          Icons.speed,
          'Сеть · ${net['interface'] ?? '—'}',
          '↓ ${bytes(net['rx_rate'], rate: true)}   ↑ ${bytes(net['tx_rate'], rate: true)}\n'
              'Получено ${bytes(net['rx'])} · отправлено ${bytes(net['tx'])}',
        ),
      ],
    );
  }

  Widget metric(IconData icon, String title, String value) => Card(
    child: ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(value),
    ),
  );

  Future<void> createSwap() async {
    final size = await showDialog<int>(
      context: context,
      builder:
          (context) => SimpleDialog(
            title: const Text('Размер файла подкачки'),
            children: [
              for (final size in [1, 2, 4, 8, 16])
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, size),
                  child: Text('$size ГиБ'),
                ),
            ],
          ),
    );
    if (size != null && mounted) {
      await run(() async {
        await api('host/swap', method: 'POST', body: {'gib': size});
        await poll();
      });
    }
  }

  Future<void> installCore(String protocol) async {
    final value = await showDialog<Record>(
      context: context,
      builder:
          (_) => EditForm(
            protocol == 'all'
                ? 'Установить все доступные ядра'
                : 'Установить $protocol',
            const {'host': 'Публичный IPv4 VPS (если нужно задать вручную)'},
          ),
    );
    if (value == null || !mounted) return;
    await run(() async {
      final result = await api(
        'host/install',
        method: 'POST',
        body: {'protocol': protocol, ...value},
      );
      if (mounted) setState(() => coreJob = result);
    });
  }

  Widget coreProgress() {
    final items = List<Record>.from(coreJob['items'] as List? ?? const []);
    return Card(
      child: Column(
        children: [
          for (final item in items)
            ListTile(
              title: Text(item['protocol'] as String),
              subtitle: SelectableText(
                [
                  switch (item['state']) {
                    'done' => 'Ядро запущено',
                    'error' => item['error'] as String,
                    'running' => 'Установка…',
                    _ => 'В очереди',
                  },
                  if (item['result'] case final Record result) ...[
                    if (result['configured'] == true) 'API управления настроен',
                    if (result['configuration_error'] case final String error)
                      error,
                    if (result['address'] case final String address) address,
                    if (result['connection_password']
                        case final String password)
                      'Пароль подключения: $password',
                    if (result['panel'] case final String address)
                      '$address${result['panel_path'] ?? ''}',
                    if (result['login'] case final String login)
                      'Логин: $login',
                    if (result['password'] case final String password)
                      'Пароль панели: $password',
                  ],
                ].join('\n'),
              ),
            ),
        ],
      ),
    );
  }

  Widget logs() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      OutlinedButton.icon(
        onPressed:
            logText.isEmpty
                ? null
                : () {
                  final link =
                      web.HTMLAnchorElement()
                        ..href =
                            Uri.dataFromString(
                              logText,
                              mimeType: 'text/plain',
                              encoding: utf8,
                            ).toString()
                        ..download = 'lalune-server-logs.txt';
                  link.click();
                },
        icon: const Icon(Icons.download_outlined),
        label: const Text('Скачать .txt'),
      ),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: SelectableText(
            logText.isEmpty ? 'Журнал пока пуст' : logText,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          ),
        ),
      ),
    ],
  );

  Widget terminal() {
    if (terminalUrl.isEmpty) {
      return const Card(
        child: ListTile(
          leading: Icon(Icons.terminal),
          title: Text('Терминал VPS'),
          subtitle: Text('Встроенный терминал пока не настроен на сервере.'),
        ),
      );
    }
    final uri = Uri.base.resolve(terminalUrl);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Введи учётные данные root в окне терминала.'),
        const SizedBox(height: 12),
        SizedBox(
          height: 520,
          child: HtmlElementView.fromTagName(
            key: ValueKey(uri.toString()),
            tagName: 'iframe',
            onElementCreated: (element) {
              final frame = element as web.HTMLIFrameElement;
              frame.src = uri.toString();
              frame.title = 'Терминал VPS';
              frame.style.border = '0';
            },
          ),
        ),
      ],
    );
  }

  Widget about() {
    const goal =
        'https://www.donationalerts.com/widget/goal/10119280?token=RzwOycyeEyFmf52Au7jU';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        metric(Icons.person_outline, 'Автор', '@Endlad7373'),
        for (final link
            in const {
              'Поддержать проект': 'https://www.donationalerts.com/r/Endlad',
              'Канал Telegram': 'https://t.me/endlad_new',
              'Сообщество': 'https://t.me/lalune_community',
              'Цель сбора': goal,
            }.entries)
          Card(
            child: ListTile(
              title: Text(link.key),
              trailing: const Icon(Icons.open_in_new),
              onTap:
                  () => web.window.open(
                    link.value,
                    '_blank',
                    'noopener,noreferrer',
                  ),
            ),
          ),
        SizedBox(
          height: 180,
          child: HtmlElementView.fromTagName(
            tagName: 'iframe',
            onElementCreated: (element) {
              final frame = element as web.HTMLIFrameElement;
              frame.src = goal;
              frame.title = 'Цель сбора';
              frame.style.border = '0';
            },
          ),
        ),
      ],
    );
  }

  Widget navigation() {
    final narrow = MediaQuery.sizeOf(context).width < 640;
    return SafeArea(
      child: SizedBox(
        width: narrow ? 65 : 174,
        child: Card(
          margin: const EdgeInsets.fromLTRB(8, 8, 0, 8),
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 5),
            shrinkWrap: true,
            children: [
              for (final (index, name, artwork, icon) in const [
                (0, 'Главная', 'connect.png', Icons.dashboard_outlined),
                (1, 'Пользователи', '', Icons.people_outline),
                (
                  2,
                  'Ядра и настройки',
                  'settings.png',
                  Icons.settings_outlined,
                ),
                (3, 'Логи', 'logs.png', Icons.list_alt_outlined),
                (4, 'Терминал', '', Icons.terminal),
                (5, 'О проекте', 'info.png', Icons.info_outline),
              ])
                Tooltip(
                  message: name,
                  excludeFromSemantics: !narrow,
                  child: ListTile(
                    selected: tab == index,
                    selectedTileColor: widget.season.accent.withValues(
                      alpha: .16,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: narrow ? 8 : 11,
                    ),
                    leading:
                        artwork.isEmpty
                            ? Icon(icon, color: widget.season.accent)
                            : Image.network(
                              widget.season.artwork(artwork),
                              width: 26,
                              height: 26,
                            ),
                    title:
                        narrow
                            ? null
                            : Text(name, style: const TextStyle(fontSize: 13)),
                    onTap: () {
                      setState(() => tab = index);
                      unawaited(poll());
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final signedIn = session != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('LaLune Panel'),
        actions: [
          PopupMenuButton<PanelSeason>(
            tooltip: 'Тема оформления',
            initialValue: widget.season,
            onSelected: widget.onTheme,
            icon: const Icon(Icons.palette_outlined),
            itemBuilder:
                (_) => [
                  for (final season in PanelSeason.values)
                    PopupMenuItem(value: season, child: Text(season.label)),
                ],
          ),
          if (signedIn) ...[
            IconButton(
              onPressed: busy ? null : () => run(refresh),
              tooltip: 'Обновить',
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              onPressed: busy ? null : () => run(signOut),
              tooltip: 'Выйти',
              icon: const Icon(Icons.logout),
            ),
          ],
        ],
      ),
      body: Row(
        children: [
          if (signedIn) navigation(),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: signedIn ? 880 : 460),
                child: ListView(
                  padding: const EdgeInsets.all(24),
                  children: [
                    if (busy) const LinearProgressIndicator(),
                    if (error != null)
                      ListTile(
                        leading: const Icon(Icons.error_outline),
                        title: Text(error!),
                      ),
                    const SizedBox(height: 12),
                    if (!signedIn) ...[
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(22),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Image.network(
                                widget.season.artwork('lune.png'),
                                height: 85,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                'Вход в панель',
                                textAlign: TextAlign.center,
                                style:
                                    Theme.of(context).textTheme.headlineSmall,
                              ),
                              const SizedBox(height: 18),
                              if (passwordMode) ...[
                                TextField(
                                  controller: username,
                                  autocorrect: false,
                                  decoration: const InputDecoration(
                                    labelText: 'Логин',
                                  ),
                                ),
                                const SizedBox(height: 12),
                              ],
                              TextField(
                                controller: passwordMode ? secret : token,
                                obscureText: true,
                                decoration: InputDecoration(
                                  labelText:
                                      passwordMode ? 'Пароль' : 'Токен панели',
                                ),
                                onSubmitted: (_) => run(signIn),
                              ),
                              const SizedBox(height: 16),
                              FilledButton(
                                onPressed: busy ? null : () => run(signIn),
                                child: const Text('Войти'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ] else if (tab == 0)
                      dashboard()
                    else if (tab == 1)
                      if (creatingClient)
                        ClientWizard(
                          presets: presets,
                          onSubmit: submitClient,
                          onCancel:
                              () => setState(() => creatingClient = false),
                        )
                      else
                        clients()
                    else if (tab == 3)
                      logs()
                    else if (tab == 4)
                      terminal()
                    else if (tab == 5)
                      about()
                    else ...[
                      if (metrics['can_install'] == true)
                        Wrap(
                          spacing: 8,
                          children: [
                            FilledButton.icon(
                              onPressed:
                                  busy || coreJob['state'] == 'running'
                                      ? null
                                      : () => installCore('all'),
                              icon: const Icon(Icons.download),
                              label: const Text(
                                'Установить все доступные ядра',
                              ),
                            ),
                            for (final protocol in installableCores)
                              OutlinedButton(
                                onPressed:
                                    busy || coreJob['state'] == 'running'
                                        ? null
                                        : () => installCore(protocol),
                                child: Text('Установить $protocol'),
                              ),
                          ],
                        ),
                      if ((coreJob['items'] as List?)?.isNotEmpty == true)
                        coreProgress(),
                      if ((settings['MRTT'] as Record?)?.isNotEmpty == true)
                        const Card(
                          child: ListTile(
                            title: Text('MRTT'),
                            subtitle: Text('Локальный API управления настроен'),
                          ),
                        ),
                      for (final protocol in fields.keys) ...[
                        Card(
                          child: ListTile(
                            title: Text(protocol),
                            subtitle: Text(
                              (settings[protocol] as Record?)?.isNotEmpty ==
                                      true
                                  ? configuredPorts(protocol, (settings[protocol] as Record?) ?? {}).isEmpty
                                      ? 'Сервер настроен'
                                      : configuredPorts(protocol, (settings[protocol] as Record?) ?? {})
                                  : 'Требуется настройка сервера',
                            ),
                            trailing: const Icon(Icons.edit_outlined),
                            onTap:
                                busy
                                    ? null
                                    : () => setState(
                                      () =>
                                          editingProtocol =
                                              editingProtocol == protocol
                                                  ? null
                                                  : protocol,
                                    ),
                          ),
                        ),
                        if (editingProtocol == protocol)
                          InlineCoreForm(
                            key: ValueKey(protocol),
                            protocol: protocol,
                            saved: (settings[protocol] as Record?) ?? {},
                            busy: busy,
                            onSave:
                                (value) => run(() async {
                                  await api(
                                    'settings/$protocol',
                                    method: 'PUT',
                                    body: value,
                                  );
                                  await refresh();
                                  if (mounted)
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text('Настройки сохранены'),
                                      ),
                                    );
                                }),
                          ),
                      ],
                      for (final core in externalCores.entries)
                        Card(
                          child: ListTile(
                            title: Text(core.key),
                            subtitle: const Text('Скачать сервер (Linux x64)'),
                            trailing: const Icon(Icons.download_outlined),
                            onTap:
                                () => web.window.open(
                                  core.value,
                                  '_blank',
                                  'noopener,noreferrer',
                                ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ClientWizard extends StatefulWidget {
  const ClientWizard({
    super.key,
    required this.presets,
    required this.onSubmit,
    required this.onCancel,
  });
  final ValueChanged<Record> onSubmit;
  final VoidCallback onCancel;
  final List<Record> presets;

  @override
  State<ClientWizard> createState() => _ClientWizardState();
}

class _ClientWizardState extends State<ClientWizard> {
  final name = TextEditingController(
    text: 'Клиент ${100 + Random.secure().nextInt(900)}',
  );
  final provider = TextEditingController();
  final data = TextEditingController();
  final presetName = TextEditingController();
  final days = TextEditingController(text: '30');
  final traffic = TextEditingController(text: '0');
  var protocol = 'RoVS';
  String? preset;
  var step = 0;
  bool useDefaults = true;

  @override
  void dispose() {
    for (final controller in [
      name,
      provider,
      data,
      presetName,
      days,
      traffic,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void advance() {
    if (step < 3) {
      setState(() => step++);
      return;
    }
    widget.onSubmit(<String, dynamic>{
      'name': name.text.trim(),
      'protocol': protocol,
      'days': int.tryParse(days.text.trim()) ?? -1,
      if (protocol == 'RoVS')
        'traffic_gib': int.tryParse(traffic.text.trim()) ?? -1,
      if (preset != null) 'preset_id': preset,
      if (!useDefaults)
        'provider_options':
            protocol == 'ToTS'
                ? {
                  'provider': provider.text.trim(),
                  'providerData': data.text.trim(),
                }
                : {'hashes': data.text.trim()},
      'preset_label': presetName.text.trim(),
    });
  }

  @override
  Widget build(BuildContext context) {
    final supported = protocol != 'Jorey';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Новый пользователь · ${step + 1}/4',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (step == 0) ...[
                    TextField(
                      controller: name,
                      decoration: const InputDecoration(
                        labelText: 'Имя клиента',
                      ),
                    ),
                    const SizedBox(height: 14),
                    DropdownButtonFormField<String>(
                      initialValue: protocol,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'Протокол'),
                      items: [
                        for (final key in fields.keys)
                          DropdownMenuItem(value: key, child: Text(key)),
                      ],
                      onChanged:
                          (value) => setState(() {
                            protocol = value ?? protocol;
                            preset = null;
                            provider.clear();
                            data.clear();
                            presetName.clear();
                          }),
                    ),
                  ],
                  if (step == 1 && supported) ...[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Использовать настройки ядра'),
                      value: useDefaults,
                      onChanged: (value) => setState(() => useDefaults = value),
                    ),
                  ],
                  if (step == 1 && supported && !useDefaults) ...[
                    if (protocol == 'ToTS')
                      TextField(
                        controller: provider,
                        enabled: preset == null,
                        decoration: const InputDecoration(
                          labelText:
                              'Провайдер (по умолчанию из настроек ядра)',
                        ),
                      ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: data,
                      enabled: preset == null,
                      maxLines: 3,
                      decoration: InputDecoration(
                        labelText:
                            protocol == 'ToTS'
                                ? 'Параметры провайдера в JSON'
                                : 'Хеши ВК',
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: presetName,
                      decoration: const InputDecoration(
                        labelText: 'Сохранить набор под именем',
                      ),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: preset ?? '',
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'Сохранённые наборы',
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: '',
                          child: Text('Новые параметры'),
                        ),
                        for (final entry in widget.presets.where(
                          (entry) => entry['protocol'] == protocol,
                        ))
                          DropdownMenuItem(
                            value: entry['id'] as String,
                            child: Text(entry['label'] as String),
                          ),
                      ],
                      onChanged:
                          (value) => setState(
                            () => preset = value == '' ? null : value,
                          ),
                    ),
                  ],
                  if (step == 1 && !supported)
                    const Text(
                      'Jorey берёт параметры соединения из настроек ядра.',
                    ),
                  if (step == 2)
                    TextField(
                      controller: days,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Действует дней',
                        helperText: '0 — бессрочно',
                      ),
                    ),
                  if (step == 3)
                    if (protocol == 'RoVS')
                      TextField(
                        controller: traffic,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Лимит трафика, ГиБ',
                          helperText:
                              '0 — без лимита. Проверка счётчика каждые 10 секунд.',
                          helperMaxLines: 3,
                        ),
                      )
                    else
                      const Text(
                        'Для этого ядра лимит трафика через панель недоступен.',
                      ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              children: [
                TextButton(
                  onPressed:
                      () =>
                          step == 0
                              ? widget.onCancel()
                              : setState(() => step--),
                  child: Text(step == 0 ? 'Отмена' : 'Назад'),
                ),
                FilledButton(
                  onPressed: advance,
                  child: Text(step < 3 ? 'Далее' : 'Создать'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class EditForm extends StatefulWidget {
  const EditForm(
    this.title,
    this.fields, {
    this.initial = const {},
    this.groups,
    this.onlyGroup = false,
    super.key,
  });
  final String title;
  final Map<String, String> fields;
  final Record initial;
  final List<Record>? groups;
  final bool onlyGroup;
  @override
  State<EditForm> createState() => _EditFormState();
}

class _EditFormState extends State<EditForm> {
  late final controllers = {
    for (final key in widget.fields.keys)
      key: TextEditingController(text: widget.initial[key]?.toString()),
  };
  String protocol = 'RoVS';
  late String group = (widget.initial['group_id'] as String?) ?? '';

  @override
  void dispose() {
    for (final controller in controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.groups != null) ...[
              if (!widget.onlyGroup)
                DropdownButtonFormField<String>(
                  initialValue: protocol,
                  decoration: const InputDecoration(labelText: 'Протокол'),
                  items: [
                    for (final p in fields.keys)
                      DropdownMenuItem(value: p, child: Text(p)),
                  ],
                  onChanged: (value) => setState(() => protocol = value!),
                ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: group,
                decoration: const InputDecoration(labelText: 'Группа'),
                items: [
                  const DropdownMenuItem(value: '', child: Text('Без группы')),
                  for (final g in widget.groups!)
                    DropdownMenuItem(
                      value: g['id'] as String,
                      child: Text(g['name'] as String),
                    ),
                ],
                onChanged: (value) => setState(() => group = value!),
              ),
              const SizedBox(height: 12),
            ],
            for (final entry in widget.fields.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: TextField(
                  controller: controllers[entry.key],
                  decoration: InputDecoration(labelText: entry.value),
                  maxLines:
                      const {'providerData', 'caPem'}.contains(entry.key)
                          ? 4
                          : 1,
                  obscureText: const {'token', 'psk'}.contains(entry.key),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(
        onPressed:
            () => Navigator.pop(context, <String, dynamic>{
              for (final entry in controllers.entries)
                entry.key: entry.value.text,
              if (widget.groups != null) 'protocol': protocol,
              if (widget.groups != null) 'group_id': group,
            }),
        child: const Text('Сохранить'),
      ),
    ],
  );
}

class InlineCoreForm extends StatefulWidget {
  const InlineCoreForm({
    super.key,
    required this.protocol,
    required this.saved,
    required this.busy,
    required this.onSave,
  });

  final String protocol;
  final Record saved;
  final bool busy;
  final ValueChanged<Record> onSave;

  @override
  State<InlineCoreForm> createState() => _InlineCoreFormState();
}

class _InlineCoreFormState extends State<InlineCoreForm> {
  static const providers = {
    'vk': 'VK',
    'vk-workspace': 'VK Workspace',
    'jazz': 'Jazz',
    'ya-docs': 'Яндекс Документы',
    'mail-docs': 'Mail Документы',
    'wb-chat': 'ВБ Чат',
    'max': 'MAX',
    'cups': 'Cups',
    'telemost': 'Телемост',
  };
  late final controllers = {
    for (final key in fields[widget.protocol]!.keys)
      key: TextEditingController(text: (widget.saved[key] ?? '').toString()),
  };
  final providerInputs = <String, TextEditingController>{};
  final enabled = <String, bool>{};
  final shares = <String, int>{};
  late String primary = widget.saved['provider'] as String? ?? 'telemost';
  String? wbSession;
  String? wbAccount;
  String? error;

  @override
  void initState() {
    super.initState();
    final saved = widget.saved['providerUi'] as Record? ?? {};
    for (final id in providers.keys) {
      final entry = saved[id] as Record? ?? {};
      enabled[id] = entry['enabled'] as bool? ?? (id == primary);
      shares[id] = (entry['share'] as int? ?? (id == primary ? 100 : 0)).clamp(
        0,
        100,
      );
      providerInputs[id] = TextEditingController();
    }
    wbAccount = widget.saved['wbAccount'] as String?;
  }

  @override
  void dispose() {
    for (final controller in [
      ...controllers.values,
      ...providerInputs.values,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void importWb() {
    final input =
        web.HTMLInputElement()
          ..type = 'file'
          ..accept = '.wb-session,application/json';
    input.onChange.first.then((_) {
      final file = input.files?.item(0);
      if (file == null || !mounted) return;
      if (file.size > 65536) {
        setState(() => error = 'Файл сессии ВБ Чата слишком большой.');
        return;
      }
      final reader = web.FileReader();
      reader.addEventListener(
        'load',
        (web.Event _) {
          if (!mounted) return;
          try {
            final raw = (reader.result as JSString).toDart;
            final value = jsonDecode(raw);
            if (value is! Record ||
                value['version'] != 1 ||
                value['user_id'] is! String ||
                value['access_token'] is! String) {
              throw const FormatException();
            }
            setState(() {
              wbSession = raw;
              wbAccount = value['user_id'] as String;
              enabled['wb-chat'] = true;
              error = null;
            });
          } catch (_) {
            setState(() => error = 'Формат файла ВБ Чата не распознан.');
          }
        }.toJS,
      );
      reader.readAsText(file);
    });
    input.click();
  }

  Widget input(String key) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: controllers[key],
      obscureText: key == 'token',
      keyboardType: key == 'port' ? TextInputType.number : TextInputType.text,
      inputFormatters: key == 'port' ? [FilteringTextInputFormatter.digitsOnly] : null,
      maxLines: key == 'caPem' || key == 'hashes' ? 3 : 1,
      decoration: InputDecoration(labelText: fields[widget.protocol]![key]),
    ),
  );

  void save() {
    if (controllers['port'] case final controller?) {
      final port = int.tryParse(controller.text.trim());
      if (port == null || port < 1 || port > 65535) {
        setState(() => error = 'Порт должен быть от 1 до 65535.');
        return;
      }
    }
    final values = <String, dynamic>{
      for (final entry in controllers.entries) entry.key: entry.value.text,
    };
    if (widget.protocol == 'ToTS') {
      final patch = <String, dynamic>{};
      for (final entry in providerInputs.entries) {
        final value = entry.value.text.trim();
        if (value.isEmpty) continue;
        try {
          final item =
              entry.key == 'vk'
                  ? {
                    'vk_call_links':
                        value
                            .split(RegExp(r'[,\s+]+'))
                            .where((item) => item.isNotEmpty)
                            .toList(),
                  }
                  : jsonDecode(value);
          if (item is! Record) throw const FormatException();
          patch[entry.key] = item;
        } catch (_) {
          setState(
            () => error = '${providers[entry.key]} — ожидается JSON-объект.',
          );
          return;
        }
      }
      values.remove('providerData');
      values['provider'] = primary;
      values['providerPatch'] = patch;
      values['providerUi'] = {
        for (final id in providers.keys)
          id: {'enabled': enabled[id], 'share': shares[id]},
      };
      if (wbSession != null) values['wbSession'] = wbSession;
    }
    setState(() => error = null);
    widget.onSave(values);
  }

  Widget provider(String id, String label) {
    final on = enabled[id] ?? false;
    final share = shares[id] ?? 0;
    final site = switch (id) {
      'vk' => 'https://vk.com/',
      'max' => 'https://web.max.ru/',
      'wb-chat' => 'https://chat.wb.ru/profile/privacySettings',
      _ => null,
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(label),
              value: on,
              onChanged:
                  widget.busy
                      ? null
                      : (value) => setState(() => enabled[id] = value),
            ),
            if (on) ...[
              Text('Доля воркеров · $share %'),
              Slider(
                value: share.toDouble(),
                min: 0,
                max: 100,
                divisions: 100,
                label: '$share %',
                onChanged:
                    widget.busy
                        ? null
                        : (value) => setState(() => shares[id] = value.round()),
              ),
              if (site != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    onPressed: () => web.window.location.assign(site),
                    icon: const Icon(Icons.open_in_new),
                    label: Text('Открыть $label'),
                  ),
                ),
              if (id == 'wb-chat') ...[
                Text(
                  wbAccount == null
                      ? 'ВБ Чат · сессия не импортирована'
                      : 'ВБ ID · $wbAccount',
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: widget.busy ? null : importWb,
                    icon: const Icon(Icons.file_upload_outlined),
                    label: const Text('Импорт .wb-session'),
                  ),
                ),
              ],
              if (id == 'max')
                const Text('Привязка группы хранится в клиенте ToTS.'),
              if (id != 'max' && id != 'vk-workspace')
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: TextField(
                    controller: providerInputs[id],
                    maxLines: 3,
                    decoration: InputDecoration(
                      labelText:
                          id == 'vk'
                              ? 'Хеши или ссылки звонков ВК'
                              : '$label · данные провайдера',
                      hintText:
                          id == 'vk'
                              ? 'Хеши через запятую'
                              : '{"url":"https://…"}',
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Настройки ${widget.protocol}',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          const Text('Порты и адреса существующих серверов. Сохранение не меняет порт прослушивания службы на VPS.'),
          const SizedBox(height: 14),
          if (controllers.containsKey('hashes')) input('hashes'),
          if (widget.protocol == 'ToTS') ...[
            DropdownButtonFormField<String>(
              initialValue: providers.containsKey(primary) ? primary : null,
              decoration: const InputDecoration(
                labelText: 'Основной провайдер',
              ),
              items: [
                for (final entry in providers.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
              onChanged:
                  widget.busy
                      ? null
                      : (value) => setState(() {
                        primary = value!;
                        enabled[value] = true;
                      }),
            ),
            const SizedBox(height: 12),
            const Text(
              'Доли сохраняются как настройки панели. Рабочее распределение воркеров задаётся в клиенте ToTS.',
            ),
            for (final entry in providers.entries)
              provider(entry.key, entry.value),
          ],
          ExpansionTile(
            initiallyExpanded: widget.saved.isEmpty,
            title: const Text('Настройки сервера'),
            children: [
              for (final key in controllers.keys)
                if (!{'hashes', 'provider', 'providerData'}.contains(key))
                  input(key),
            ],
          ),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          const SizedBox(height: 10),
          FilledButton(
            onPressed: widget.busy ? null : save,
            child: const Text('Сохранить настройки'),
          ),
        ],
      ),
    ),
  );
}
