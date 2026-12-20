// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/server_ssh_install.dart';
import '../state/saved_servers.dart';
import '../state/server_install_job.dart';
import 'glass_dialog.dart';
import 'point_dialog.dart';
import 'server_ssh_dialog.dart';

Future<void> showSavedServers(BuildContext context) async {
  await showPointDialog<void>(
    context: context,
    builder:
        (context) => Consumer(
          builder: (context, ref, _) {
            final running = ref.watch(
              serverInstallJobProvider.select((job) => job.running),
            );
            return GlassAlertDialog(
              title: const Text('Сохранённые серверы'),
              scrollable: true,
              content: ref
                  .watch(savedServersProvider)
                  .when(
                    loading: () => const LinearProgressIndicator(),
                    error:
                        (_, _) => const Text(
                          'Не удалось открыть защищённое хранилище.',
                        ),
                    data:
                        (servers) =>
                            servers.isEmpty
                                ? const Text(
                                  'После установки или обновления по SSH сервер появится здесь.',
                                )
                                : Column(
                                  children: [
                                    for (final server in servers)
                                      _ServerTile(
                                        key: ValueKey(server['key']),
                                        server: server,
                                        running: running,
                                      ),
                                  ],
                                ),
                  ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Закрыть'),
                ),
              ],
            );
          },
        ),
  );
}

class _ServerTile extends StatefulWidget {
  const _ServerTile({super.key, required this.server, required this.running});
  final Map<String, dynamic> server;
  final bool running;

  @override
  State<_ServerTile> createState() => _ServerTileState();
}

class _ServerTileState extends State<_ServerTile> {
  bool _reveal = false;

  @override
  Widget build(BuildContext context) {
    final server = widget.server;
    final label = server['protocol'] as String;
    final host = server['host'] as String;
    final panel = Uri.tryParse(server['panel'] as String? ?? '');
    return ExpansionTile(
      title: Text('$label · $host'),
      onExpansionChanged: (open) {
        if (!open && _reveal) setState(() => _reveal = false);
      },
      children: [
        if (panel != null &&
            panel.scheme == 'https' &&
            (panel.host == host || label == SshServerProtocol.panel.label)) ...[
          SelectableText(panel.toString()),
          TextButton.icon(
            onPressed: () async {
              try {
                if (await launchUrl(
                  panel,
                  mode: LaunchMode.externalApplication,
                )) {
                  return;
                }
              } catch (_) {}
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Не удалось открыть панель')),
                );
              }
            },
            icon: const Icon(Icons.open_in_new),
            label: const Text('Открыть панель'),
          ),
        ],
        if (server['panelUser'] case final String login)
          SelectableText('Логин панели: $login'),
        if (server['password'] != null || server['tunnelPassword'] != null)
          TextButton(
            onPressed: () => setState(() => _reveal = !_reveal),
            child: Text(_reveal ? 'Скрыть пароли' : 'Показать пароли'),
          ),
        if (_reveal) ...[
          if (server['password'] case final String password)
            SelectableText(
              label == SshServerProtocol.panel.label
                  ? 'Токен панели: $password'
                  : 'Пароль панели: $password',
            ),
          if (server['tunnelPassword'] case final String password)
            SelectableText('Пароль подключения: $password'),
        ],
        if (label != SshServerProtocol.panel.label)
          OutlinedButton(
            onPressed:
                widget.running
                    ? null
                    : () => showServerSshDialog(
                      context,
                      label == SshServerProtocol.panel.label
                          ? SshServerProtocol.panel
                          : label == 'RoVS'
                          ? SshServerProtocol.rovs
                          : SshServerProtocol.tots,
                      host: host,
                      port: server['port'] as int,
                      login: server['sshUser'] as String,
                    ),
            child: const Text('Настроить SSH-доступ'),
          ),
      ],
    );
  }
}
