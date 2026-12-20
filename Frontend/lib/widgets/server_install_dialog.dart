// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/server_ssh_install.dart';
import 'glass_dialog.dart';
import 'point_dialog.dart';
import 'server_ssh_dialog.dart';

const _csqttCommand = r'''(
  set -eu
  f="$PWD/install-csqtt.sh"
  printf '%s  %s\n' '7063dc0bf813ac51a34ca112a190166857df94bc3023e44a40cd5dbfbdac701e' "$f" | sha256sum -c
  if [ "$(id -u)" -eq 0 ]; then bash "$f"; else sudo bash "$f"; fi
)''';

const _totsCommand = r'''(
  set -eu
  f=$(mktemp)
  trap 'rm -f -- "$f"' EXIT
  curl -fsSL --proto '=https' 'https://raw.githubusercontent.com/Endlad2/ToTS/07b57604b55b12fa04376f37eb1df2a05f2a3562/scripts/install-server.sh' -o "$f"
  if [ "$(id -u)" -eq 0 ]; then bash "$f"; else sudo bash "$f"; fi
)''';

const _freeTurnCommand = r'''(
  set -eu
  f=$(mktemp)
  trap 'rm -f -- "$f"' EXIT
  curl -fsSL --proto '=https' 'https://raw.githubusercontent.com/Endlad2/free-turn-proxy/465486ba96c4c2ff93443682ec900510b2e0ff9e/scripts/install.sh' -o "$f"
  printf '%s  %s\n' '91fcea2aa5558d019431da31aa1f32baa0ffb943600529810e073ffa22f83100' "$f" | sha256sum -c
  if [ "$(id -u)" -eq 0 ]; then bash "$f"; else sudo bash "$f"; fi
)''';

const _swgPanelCommand = r'''(
  set -eu
  f=$(mktemp)
  trap 'rm -f -- "$f"' EXIT
  curl -fsSL --proto '=https' 'https://raw.githubusercontent.com/Endlad2/swg-panel/1f80fe6ebeed4102ef7d2f0bc3cb19fad09fb7f1/bootstrap.sh' -o "$f"
  printf '%s  %s\n' '165f71c1379e07fdddbece9e0b5ae3d3b68503be85508932f2785c1d1203108f' "$f" | sha256sum -c
  if [ "$(id -u)" -eq 0 ]; then bash "$f"; else sudo bash "$f"; fi
)''';

enum _Protocol {
  csqtt(
    'CSQTT 2.5 / 2.1.9',
    'Ubuntu или Debian с systemd, x64 или ARM64. Скачай install-csqtt.sh '
        'из приватного репозитория, перенеси файл на VPS и запусти команду рядом с ним.',
    'mikhail384/csqtt-prerelise/blob/d63776fe34a5372064d4a2283aa1e8ffeef021f4/install-csqtt.sh',
    _csqttCommand,
  ),
  csqttr(
    'CSQTTR',
    'Открой раздел установки сервера в приложении CSQTTR и укажи SSH-доступ к VPS.',
    'Endlad2/csqttr-core',
  ),
  rovs(
    'RoVS',
    'Linux VPS с systemd, x64 или ARM64. Для установки понадобятся данные SSH.',
    'Endlad2/RoVS#установка-сервера-из-android',
  ),
  tots(
    'ToTS',
    'Linux VPS x64 с systemd. LaLune установит ToTS, укажет IPv4 сервера и запустит службу.',
    'Endlad2/ToTS',
    _totsCommand,
  ),
  wdtt(
    'WDTT / WDTToR',
    'Для сервера используй инструкции оригинального WDTT. WDTToR подключается к этому серверу.',
    'amurcanov/proxy-turn-vk-android',
  ),
  qwdtt(
    'qWDTT',
    'Добавь VPS на вкладке «Серверы» в приложении qWDTT и запусти установку.',
    'Endlad2/qWDTT',
  ),
  mrtt(
    'MRTT',
    'Открой раздел развёртывания сервера в приложении MRTT и укажи SSH-доступ к VPS.',
    'Endlad2/MRTT',
  ),
  mdtt(
    'MDTT',
    'Для серверной привязки TURN через MDTT используй развёртывание из приложения MRTT.',
    'Endlad2/MRTT',
  ),
  freeTurn(
    'FreeTurn',
    'Запусти установщик на VPS и выбери параметры сервера. '
        'Развёртывание также доступно в Android-приложении FreeTurn.',
    'Endlad2/free-turn-proxy/blob/465486ba96c4c2ff93443682ec900510b2e0ff9e/docs/deploy.md',
    _freeTurnCommand,
  ),
  swgPanel(
    'swgPanel',
    'Установка панели управления на Linux VPS. В меню установщика выбери '
        'роль сервера и способ установки. Панель управляет несколькими протоколами.',
    'Endlad2/swg-panel#quick-start',
    _swgPanelCommand,
  ),
  paperFlux(
    'PaperFlux',
    'Для приложения PaperFlux Android нужен сервер PaperFlux с протоколом '
        'Session. Ссылка на сервер и инструкция подключения есть в проекте.',
    'Endlad2/PaperFluxAndroid',
  );

  const _Protocol(this.label, this.instructions, this.project, [this.command]);

  final String label;
  final String instructions;
  final String project;
  final String? command;
}

Future<void> showServerInstallDialog(BuildContext context) async {
  await showPointDialog<void>(
    context: context,
    builder: (_) => const _ServerInstallDialog(),
  );
}

class _ServerInstallDialog extends StatefulWidget {
  const _ServerInstallDialog();

  @override
  State<_ServerInstallDialog> createState() => _ServerInstallDialogState();
}

class _ServerInstallDialogState extends State<_ServerInstallDialog> {
  _Protocol _protocol = _Protocol.csqtt;
  String? _status;

  Future<void> _copyCommand() async {
    final protocol = _protocol;
    await Clipboard.setData(ClipboardData(text: protocol.command!));
    if (mounted && protocol == _protocol) {
      setState(
        () => _status = 'Команда скопирована. Вставь её в терминал VPS.',
      );
    }
  }

  Future<void> _openInstructions() async {
    final protocol = _protocol;
    final uri = Uri.parse('https://github.com/${protocol.project}');
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // Keep the documentation reachable without a registered browser.
    }
    await Clipboard.setData(ClipboardData(text: uri.toString()));
    if (mounted && protocol == _protocol) {
      setState(() => _status = 'Ссылка на инструкцию скопирована.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final command = _protocol.command;
    final ssh = switch (_protocol) {
      _Protocol.rovs => SshServerProtocol.rovs,
      _Protocol.tots => SshServerProtocol.tots,
      _ => null,
    };
    return GlassAlertDialog(
      title: const Text('Установка сервера'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<_Protocol>(
            initialValue: _protocol,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Протокол'),
            items: [
              for (final protocol in _Protocol.values)
                DropdownMenuItem(value: protocol, child: Text(protocol.label)),
            ],
            onChanged: (protocol) {
              if (protocol == null) return;
              setState(() {
                _protocol = protocol;
                _status = null;
              });
            },
          ),
          const SizedBox(height: 16),
          Text(_protocol.instructions),
          if (_status case final status?) ...[
            const SizedBox(height: 12),
            Text(
              status,
              style: TextStyle(color: Theme.of(context).colorScheme.primary),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Закрыть'),
        ),
        if (command != null && ssh == null)
          TextButton(
            onPressed: _openInstructions,
            child: Text(
              _protocol == _Protocol.csqtt ? 'Файл установщика' : 'Инструкция',
            ),
          ),
        FilledButton.icon(
          onPressed:
              ssh != null
                  ? () => chooseServerForInstall(context, ssh)
                  : command == null
                  ? _openInstructions
                  : _copyCommand,
          icon: Icon(
            ssh != null
                ? Icons.dns_outlined
                : command == null
                ? Icons.open_in_new
                : Icons.copy_outlined,
          ),
          label: Text(
            ssh != null
                ? 'Установить по SSH'
                : command == null
                ? 'Открыть инструкцию'
                : 'Скопировать команду',
          ),
        ),
      ],
    );
  }
}
