// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/panel_public_port.dart';
import '../api/server_ssh_install.dart';
import '../state/server_install_job.dart';
import '../state/saved_servers.dart';
import 'glass_dialog.dart';
import 'point_dialog.dart';

Future<void> chooseServerForInstall(
  BuildContext context,
  SshServerProtocol protocol, {
  WidgetRef? ref,
}) async {
  if (protocol == SshServerProtocol.panel && !supportsPanelInstaller) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text(panelInstallerUnavailable)),
    );
    return;
  }
  String? panelDomain;
  int? panelPublicPort;
  if (protocol == SshServerProtocol.panel) {
    final address = await showPointDialog<({String? domain, int? publicPort})>(
      context: context,
      builder: (_) => const _PanelAddressDialog(),
    );
    if (address == null || !context.mounted) return;
    panelDomain = address.domain;
    panelPublicPort = address.publicPort;
  }
  if (!supportsSavedServers) {
    await showServerSshDialog(
      context,
      protocol,
      panelDomain: panelDomain,
      panelPublicPort: panelPublicPort,
    );
    return;
  }
  if (protocol == SshServerProtocol.panel && ref != null) {
    final servers = ref.read(savedServersProvider).valueOrNull;
    final targets = <String, Map<String, dynamic>>{
      for (final server in servers ?? <Map<String, dynamic>>[])
        if (server['sshAccess'] case {
          'fingerprint': final String pin,
        } when pin.isNotEmpty)
          '${server['sshUser']}@${server['host']}:${server['port']}': server,
    };
    if (targets.length == 1) {
      final target = targets.values.single;
      await showServerSshDialog(
        context,
        protocol,
        host: target['host'] as String,
        port: target['port'] as int,
        login: target['sshUser'] as String,
        access: target['sshAccess'] as Map<String, dynamic>,
        autoStart: true,
        panelDomain: panelDomain,
        panelPublicPort: panelPublicPort,
      );
      return;
    }
  }
  final selected = await showPointDialog<Map<String, dynamic>>(
    context: context,
    builder:
        (context) => Consumer(
          builder: (context, ref, _) {
            return GlassAlertDialog(
              title: const Text('Выбрать VPS'),
              scrollable: true,
              content: ref
                  .watch(savedServersProvider)
                  .when(
                    loading: () => const LinearProgressIndicator(),
                    error:
                        (_, _) => const Text(
                          'Не удалось прочитать сохранённые серверы.',
                        ),
                    data: (servers) {
                      final targets = <String, Map<String, dynamic>>{};
                      for (final server in servers) {
                        final key =
                            '${server['sshUser']}@${server['host']}:${server['port']}';
                        if (!targets.containsKey(key) ||
                            server['sshAccess'] != null) {
                          targets[key] = server;
                        }
                      }
                      return targets.isEmpty
                          ? const Text(
                            'Добавь первый VPS и сохрани SSH-доступ для следующих установок.',
                          )
                          : Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final target in targets.entries)
                                ListTile(
                                  title: Text(target.key),
                                  subtitle: Text(
                                    target.value['sshAccess'] == null
                                        ? 'Один раз укажи SSH-доступ'
                                        : 'SSH-доступ сохранён',
                                  ),
                                  onTap:
                                      () =>
                                          Navigator.pop(context, target.value),
                                ),
                            ],
                          );
                    },
                  ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Назад'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, <String, dynamic>{}),
                  child: const Text('Новый VPS'),
                ),
              ],
            );
          },
        ),
  );
  if (!context.mounted || selected == null) return;
  await showServerSshDialog(
    context,
    protocol,
    host: selected['host'] as String? ?? '',
    port: selected['port'] as int? ?? 22,
    login: selected['sshUser'] as String? ?? 'root',
    access: selected['sshAccess'] as Map<String, dynamic>?,
    panelDomain: panelDomain,
    panelPublicPort: panelPublicPort,
    autoStart:
        protocol == SshServerProtocol.panel && selected['sshAccess'] != null,
  );
}

Future<void> showServerSshDialog(
  BuildContext context,
  SshServerProtocol protocol, {
  String host = '',
  int port = 22,
  String login = 'root',
  Map<String, dynamic>? access,
  bool autoStart = false,
  String? panelDomain,
  int? panelPublicPort,
}) async {
  if (protocol == SshServerProtocol.panel && !supportsPanelInstaller) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text(panelInstallerUnavailable)),
    );
    return;
  }
  await showPointDialog<void>(
    context: context,
    barrierDismissible: false,
    builder:
        (_) => _ServerSshDialog(
          protocol: protocol,
          host: host,
          port: port,
          login: login,
          access: access,
          autoStart: autoStart,
          panelDomain: panelDomain,
          panelPublicPort: panelPublicPort,
        ),
  );
}

class _ServerSshDialog extends ConsumerStatefulWidget {
  const _ServerSshDialog({
    required this.protocol,
    required this.host,
    required this.port,
    required this.login,
    required this.access,
    required this.autoStart,
    required this.panelDomain,
    required this.panelPublicPort,
  });

  final SshServerProtocol protocol;
  final String host;
  final int port;
  final String login;
  final Map<String, dynamic>? access;
  final bool autoStart;
  final String? panelDomain;
  final int? panelPublicPort;

  @override
  ConsumerState<_ServerSshDialog> createState() => _ServerSshDialogState();
}

class _ServerSshDialogState extends ConsumerState<_ServerSshDialog> {
  final _form = GlobalKey<FormState>();
  late final _host = TextEditingController(text: widget.host);
  late final _port = TextEditingController(text: '${widget.port}');
  late final _login = TextEditingController(text: widget.login);
  final _password = TextEditingController();
  final _passphrase = TextEditingController();
  final _sudo = TextEditingController();
  String? _key;
  String? _keyName;
  bool _useKey = false;
  bool _busy = false;
  bool _verified = false;
  bool _saveAccess = true;
  String? _fingerprint;
  String? _error;
  ServerInstallResult? _result;

  @override
  void initState() {
    super.initState();
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _install();
      });
    }
  }

  @override
  void dispose() {
    for (final controller in [
      _host,
      _port,
      _login,
      _password,
      _passphrase,
      _sudo,
    ]) {
      controller.dispose();
    }
    _key = null;
    super.dispose();
  }

  Future<void> _pickKey() async {
    try {
      final picked = await FilePicker.platform.pickFiles(withData: false);
      if (picked == null || !mounted || _busy) return;
      final file = picked.files.single;
      if (file.size > 65536) throw const FormatException();
      final path = file.path;
      final bytes = path == null ? file.bytes : await File(path).readAsBytes();
      if (bytes == null || bytes.length > 65536) throw const FormatException();
      final key = utf8.decode(bytes);
      if (!key.contains('PRIVATE KEY-----')) throw const FormatException();
      if (mounted && !_busy) {
        setState(() {
          _key = key;
          _keyName = file.name;
          _error = null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Не удалось прочитать приватный SSH-ключ.');
      }
    }
  }

  Future<bool> _verifyHost(String algorithm, String fingerprint) async {
    if (!mounted) return false;
    final pinned = widget.access?['fingerprint'] as String?;
    if (pinned != null) {
      if (pinned != fingerprint) return false;
      _fingerprint = fingerprint;
      setState(() => _verified = true);
      return true;
    }
    final accepted =
        await showPointDialog<bool>(
          context: context,
          builder:
              (context) => GlassAlertDialog(
                title: const Text('Ключ сервера SSH'),
                content: SelectableText(
                  '${_host.text.trim()}:${_port.text.trim()}\n$algorithm\n$fingerprint\n\n'
                  'Сверь отпечаток с ключом своего VPS перед подключением.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Отмена'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Отпечаток совпадает'),
                  ),
                ],
              ),
        ) ??
        false;
    if (mounted && accepted) {
      _fingerprint = fingerprint;
      setState(() => _verified = true);
    }
    return accepted;
  }

  Future<void> _install() async {
    final saved = widget.access;
    if (_busy || (saved == null && !_form.currentState!.validate())) return;
    if (saved == null && _useKey && _key == null) {
      setState(() => _error = 'Выбери файл приватного SSH-ключа.');
      return;
    }
    setState(() {
      _busy = true;
      _verified = false;
      _fingerprint = null;
      _error = null;
    });
    try {
      final job = ref.read(serverInstallJobProvider.notifier);
      final key =
          saved != null
              ? saved['privateKey'] as String?
              : _useKey
              ? _key
              : null;
      final passphrase =
          saved != null ? saved['passphrase'] as String? : _passphrase.text;
      final password =
          saved != null
              ? saved['password'] as String? ?? ''
              : _useKey
              ? ''
              : _password.text;
      final sudo = saved != null ? saved['sudo'] as String? ?? '' : _sudo.text;
      final keepAccess = saved != null || _saveAccess;
      final result = await job.run(
        (progress) => installServerOverSsh(
          protocol: widget.protocol,
          host: _host.text.trim(),
          port: int.parse(_port.text.trim()),
          username: _login.text.trim(),
          password: password,
          privateKey: key,
          passphrase: passphrase?.isEmpty == true ? null : passphrase,
          sudoPassword: sudo,
          panelDomain: widget.panelDomain,
          panelPublicPort: widget.panelPublicPort,
          verifyHost: _verifyHost,
          onProgress: progress,
        ),
        server: (
          protocol: widget.protocol,
          host: _host.text.trim(),
          port: int.parse(_port.text.trim()),
          sshUser: _login.text.trim(),
        ),
        sshAccess:
            () =>
                keepAccess && _fingerprint != null
                    ? {
                      'fingerprint': _fingerprint!,
                      if (key != null) 'privateKey': key,
                      if (passphrase?.isNotEmpty == true)
                        'passphrase': passphrase!,
                      if (password.isNotEmpty) 'password': password,
                      if (sudo.isNotEmpty) 'sudo': sudo,
                    }
                    : null,
      );
      if (mounted && result != null) {
        _password.clear();
        _passphrase.clear();
        _sudo.clear();
        setState(() {
          _key = null;
          _result = result;
        });
      } else if (mounted) {
        setState(() => _error = ref.read(serverInstallJobProvider).error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    bool secret = false,
    String? Function(String?)? validate,
    TextInputType? keyboard,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextFormField(
      controller: controller,
      enabled: !_busy,
      obscureText: secret,
      enableSuggestions: !secret,
      autocorrect: false,
      keyboardType: keyboard,
      decoration: InputDecoration(labelText: label),
      validator: validate,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final job = ref.watch(serverInstallJobProvider);
    return PopScope(
      canPop: !_busy || _verified,
      child: GlassAlertDialog(
        scrollable: true,
        title: Text('Установка ${widget.protocol.label}'),
        content:
            result != null
                ? ServerInstallResultDetails(result: result)
                : widget.access != null
                ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('${widget.login}@${widget.host}:${widget.port}'),
                    if (_busy) ...[
                      const SizedBox(height: 12),
                      LinearProgressIndicator(value: job.percent / 100),
                      Text('${job.percent}% · ${job.status}'),
                    ],
                    if (_error case final error?) Text(error),
                  ],
                )
                : Form(
                  key: _form,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _field(
                        'IPv4 VPS',
                        _host,
                        keyboard: TextInputType.url,
                        validate:
                            (value) =>
                                InternetAddress.tryParse(
                                          value?.trim() ?? '',
                                        )?.type ==
                                        InternetAddressType.IPv4
                                    ? null
                                    : 'Укажи IPv4 сервера',
                      ),
                      _field(
                        'Порт SSH',
                        _port,
                        keyboard: TextInputType.number,
                        validate: (value) {
                          final port = int.tryParse(value?.trim() ?? '');
                          return port != null && port >= 1 && port <= 65535
                              ? null
                              : 'Порт от 1 до 65535';
                        },
                      ),
                      _field(
                        'Логин SSH',
                        _login,
                        validate:
                            (text) =>
                                RegExp(
                                      r'^[A-Za-z0-9_.-]+$',
                                    ).hasMatch(text?.trim() ?? '')
                                    ? null
                                    : 'Укажи логин',
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Войти по SSH-ключу'),
                        value: _useKey,
                        onChanged:
                            _busy
                                ? null
                                : (value) => setState(() => _useKey = value),
                      ),
                      if (_useKey) ...[
                        OutlinedButton.icon(
                          onPressed: _busy ? null : _pickKey,
                          icon: const Icon(Icons.key),
                          label: Text(_keyName ?? 'Выбрать приватный ключ'),
                        ),
                        _field(
                          'Пароль ключа (если задан)',
                          _passphrase,
                          secret: true,
                        ),
                      ] else
                        _field(
                          'Пароль SSH',
                          _password,
                          secret: true,
                          validate:
                              (text) =>
                                  text?.isNotEmpty == true
                                      ? null
                                      : 'Укажи пароль SSH',
                        ),
                      _field(
                        'Пароль sudo (если требуется)',
                        _sudo,
                        secret: true,
                        validate:
                            (text) =>
                                RegExp(r'[\r\n]').hasMatch(text ?? '')
                                    ? 'Пароль должен быть в одной строке'
                                    : null,
                      ),
                      if (supportsSavedServers)
                        CheckboxListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text(
                            'Сохранить SSH-доступ на этом устройстве',
                          ),
                          value: _saveAccess,
                          onChanged:
                              _busy
                                  ? null
                                  : (value) => setState(
                                    () => _saveAccess = value ?? false,
                                  ),
                        ),
                      if (_busy) ...[
                        LinearProgressIndicator(value: job.percent / 100),
                        Text('${job.percent}% · ${job.status}'),
                      ],
                      if (_error case final error?)
                        Text(
                          error,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                    ],
                  ),
                ),
        actions: [
          TextButton(
            onPressed:
                _busy && !_verified ? null : () => Navigator.pop(context),
            child: Text(_busy ? 'Свернуть' : 'Закрыть'),
          ),
          if (result == null)
            FilledButton(
              onPressed: _busy ? null : _install,
              child: Text(
                widget.access == null
                    ? 'Подключиться и установить'
                    : 'Установить',
              ),
            ),
        ],
      ),
    );
  }
}

class ServerInstallResultDetails extends StatelessWidget {
  const ServerInstallResultDetails({super.key, required this.result});

  final ServerInstallResult result;

  @override
  Widget build(BuildContext context) {
    return SelectableText(
      [
        result.updated
            ? 'Сервер обновлён. Конфигурация и порты сохранены.'
            : 'Сервер установлен. Служба запущена.',
        if (result.panel case final panel?) 'Панель: $panel',
        if (result.password case final password?) ...[
          if (result.panelUser case final login?) 'Логин: $login',
          result.panelUser == null
              ? 'Токен панели: $password'
              : 'Пароль панели: $password',
        ],
        if (result.tunnelPassword case final password?)
          'Пароль подключения: $password',
      ].join('\n'),
    );
  }
}

class _PanelAddressDialog extends StatefulWidget {
  const _PanelAddressDialog();

  @override
  State<_PanelAddressDialog> createState() => _PanelAddressDialogState();
}

class _PanelAddressDialogState extends State<_PanelAddressDialog> {
  final _domain = TextEditingController();
  final _publicPort = TextEditingController();
  String? _portError;
  bool _useDomain = false;
  String? _error;

  @override
  void dispose() {
    _domain.dispose();
    _publicPort.dispose();
    super.dispose();
  }

  void _submit() {
    final domain = _domain.text.trim().toLowerCase();
    if (_useDomain && !validPanelDomain(domain)) {
      setState(() => _error = 'Введи домен, например panel.example.com');
      return;
    }
    final rawPort = _publicPort.text.trim();
    final publicPort = rawPort.isEmpty ? null : int.tryParse(rawPort);
    if (rawPort.isNotEmpty &&
        (publicPort == null || !validPanelPublicPort(publicPort))) {
      setState(() => _portError = 'Укажи порт от 1 до 65535, кроме 80');
      return;
    }
    Navigator.pop(
      context,
      (domain: _useDomain ? domain : null, publicPort: publicPort),
    );
  }

  @override
  Widget build(BuildContext context) => GlassAlertDialog(
    title: const Text('Адрес LaLune Panel'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<bool>(
          initialValue: _useDomain,
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: 'Сертификат Let’s Encrypt',
          ),
          items: const [
            DropdownMenuItem(value: false, child: Text('Для IPv4 сервера')),
            DropdownMenuItem(value: true, child: Text('Для домена')),
          ],
          onChanged:
              (value) => setState(() {
                _useDomain = value ?? false;
                _error = null;
              }),
        ),
        const SizedBox(height: 12),
        if (_useDomain)
          TextField(
            controller: _domain,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(labelText: 'Домен', errorText: _error),
            onSubmitted: (_) => _submit(),
          ),
        const SizedBox(height: 12),
        TextField(
          controller: _publicPort,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: 'Внешний HTTPS-порт панели',
            hintText: '443 (или текущий при обновлении)',
            errorText: _portError,
          ),
          onChanged: (_) => setState(() => _portError = null),
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 8),
        Text(
          _useDomain
              ? 'Направь домен на VPS. Открой TCP-порт 80 для сертификата и выбранный HTTPS-порт.'
              : 'Нужен публичный IPv4 VPS. Открой TCP-порт 80 для сертификата и выбранный HTTPS-порт.',
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Продолжить')),
    ],
  );
}
