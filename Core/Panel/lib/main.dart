import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

const fields = <String, Map<String, String>>{
  'RoVS': {
    'url': 'Адрес API ядра',
    'token': 'API-токен',
    'host': 'Публичный хост',
    'port': 'Порт',
    'hashes': 'Хеши звонков (если нужны)',
    'caPem': 'CA в формате PEM (для частного сертификата)',
  },
  'CSQTTR': {
    'url': 'Адрес API ядра',
    'token': 'API-токен',
    'host': 'Публичный хост',
    'port': 'Порт',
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

void main() => runApp(
  MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'LaLune Panel',
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xff9caeff),
        brightness: Brightness.dark,
      ),
      scaffoldBackgroundColor: const Color(0xff10172b),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
      ),
    ),
    home: const Panel(),
  ),
);

typedef Record = Map<String, dynamic>;

class Panel extends StatefulWidget {
  const Panel({super.key});
  @override
  State<Panel> createState() => _PanelState();
}

class _PanelState extends State<Panel> {
  final token = TextEditingController();
  final http.Client client = http.Client();
  String? session;
  String? error;
  bool busy = false;
  int tab = 0;
  List<Record> configs = [];
  List<Record> groups = [];
  Record settings = {};

  @override
  void dispose() {
    client.close();
    token.dispose();
    super.dispose();
  }

  Future<Record> api(String path, {String method = 'GET', Record? body}) async {
    final request = http.Request(method, Uri.base.resolve('/api/$path'));
    request.headers['Authorization'] = 'Bearer ${session ?? token.text.trim()}';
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
    final value = await showDialog<Record>(
      context: context,
      builder:
          (_) => EditForm(
            'Создать конфиг',
            const {'name': 'Имя клиента', 'expiry': 'Дата ГГГГ-ММ-ДД или 0'},
            initial: const {'expiry': '0'},
            groups: groups,
          ),
    );
    if (value != null && mounted) {
      await run(() async {
        final created = await api('configs', method: 'POST', body: value);
        await refresh();
        if (mounted) await details(created);
      });
    }
  }

  Future<void> editSettings(String protocol) async {
    final value = await showDialog<Record>(
      context: context,
      builder:
          (_) => EditForm(
            protocol,
            fields[protocol]!,
            initial: (settings[protocol] as Record?) ?? {},
          ),
    );
    if (value != null && mounted) {
      await run(() async {
        await api('settings/$protocol', method: 'PUT', body: value);
        await refresh();
      });
    }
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
      subtitle: Text('${record['protocol']} · ${expiration(record)}'),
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

  @override
  Widget build(BuildContext context) {
    final signedIn = session != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('LaLune Panel'),
        actions:
            signedIn
                ? [
                  IconButton(
                    onPressed: busy ? null : () => run(refresh),
                    tooltip: 'Обновить',
                    icon: const Icon(Icons.refresh),
                  ),
                  IconButton(
                    onPressed:
                        busy
                            ? null
                            : () => setState(() {
                              session = null;
                              error = null;
                              configs = [];
                              groups = [];
                              settings = {};
                            }),
                    tooltip: 'Выйти',
                    icon: const Icon(Icons.logout),
                  ),
                ]
                : null,
      ),
      bottomNavigationBar:
          signedIn
              ? NavigationBar(
                selectedIndex: tab,
                onDestinationSelected: (index) => setState(() => tab = index),
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.people_outline),
                    label: 'Клиенты',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.settings_outlined),
                    label: 'Настройки',
                  ),
                ],
              )
              : null,
      body: Center(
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
                TextField(
                  controller: token,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: 'Токен панели'),
                  onSubmitted: (_) => run(refresh),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: busy ? null : () => run(refresh),
                  child: const Text('Войти'),
                ),
              ] else if (tab == 0)
                clients()
              else
                ...fields.keys.map(
                  (protocol) => Card(
                    child: ListTile(
                      title: Text(protocol),
                      subtitle: Text(
                        (settings[protocol] as Record?)?.isNotEmpty == true
                            ? 'Сервер настроен'
                            : 'Требуется настройка сервера',
                      ),
                      trailing: const Icon(Icons.edit_outlined),
                      onTap: busy ? null : () => editSettings(protocol),
                    ),
                  ),
                ),
            ],
          ),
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
