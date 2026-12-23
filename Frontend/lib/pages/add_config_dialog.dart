// SPDX-License-Identifier: Apache-2.0
//
// Диалог добавления конфига. Контроллер принадлежит State диалога,
// поэтому живёт столько же, сколько TextField, и корректно освобождается
// при закрытии через кнопку, системный Back или нажатие вне модалки.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../utils/config_input.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/glass_select.dart';
import '../widgets/toast.dart';
import '../widgets/point_dialog.dart';

class AddConfigResult {
  final String protocol;
  final String link;
  const AddConfigResult(this.protocol, this.link);
}

const _protocols = <String>[
  'CSQTT 2.1.9',
  'CSQTT 2.5.1',
  'CSQTTR',
  'RoVS',
  'ToTS',
  'Jorey',
  'Soar',
  'LaLuneSUB',
];

List<String> protocolsForCurrentPlatform() => List.of(_protocols);

String _placeholderFor(String protocol) {
  switch (protocol) {
    case 'LaLuneSUB':
      return 'http(s)://…, dns://… или data:application/json;base64,…';
    case 'ToTS':
      return 'tots://eyJ2ZXJzaW9uIjoxLC4uLn0';
    case 'Soar':
      return 'soar://<base64url>';
    case 'Jorey':
      return 'jorey://<base64url>';
    case 'WDTToR':
      return 'wdtt://host:56000:56001:9000:пароль:хеш1,хеш2';
    case 'MRTT':
      return 'mrtt://<base64url>';
    default:
      return 'csqtt://connect?v=2&host=...&peer=...&password=...&hashes=h1+h2';
  }
}

Future<AddConfigResult?> showAddConfigDialog(BuildContext context) {
  final lightweight =
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  return showPointDialog<AddConfigResult>(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.transparent,
    useRootNavigator: true,
    fade: !lightweight,
    builder: (_) => _AddConfigDialog(lightweight: lightweight),
  );
}

class _AddConfigDialog extends StatefulWidget {
  const _AddConfigDialog({required this.lightweight});

  final bool lightweight;

  @override
  State<_AddConfigDialog> createState() => _AddConfigDialogState();
}

class _AddConfigDialogState extends State<_AddConfigDialog>
    with WidgetsBindingObserver {
  late final TextEditingController _linkController;
  final _linkFocus = FocusNode();
  final _linkKey = GlobalKey();
  String _protocol = 'CSQTT 2.1.9';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _linkController = TextEditingController();
  }

  @override
  void didChangeMetrics() {
    // On landscape tablets the keyboard can shrink the dialog after the field
    // receives focus. Reveal it again once the inset animation has settled.
    if (!_linkFocus.hasFocus) return;
    Future<void>.delayed(const Duration(milliseconds: 300), () {
      final field = _linkKey.currentContext;
      if (mounted && _linkFocus.hasFocus && field != null) {
        Scrollable.ensureVisible(
          field,
          duration: const Duration(milliseconds: 180),
          alignment: 1,
        );
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _linkFocus.dispose();
    _linkController.dispose();
    super.dispose();
  }

  void _save() {
    var link = _linkController.text.trim();
    if (link.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Введите ссылку')));
      return;
    }
    if (_protocol == 'Jorey' || _protocol == 'Soar') {
      final config = detectConfigInput(link);
      if (config == null || config.protocol != _protocol) {
        Toast.show(context, 'Введите корректную ссылку ${_protocol.toLowerCase()}://', isError: true);
        return;
      }
      link = config.payload;
    }
    Navigator.of(
      context,
      rootNavigator: true,
    ).pop(AddConfigResult(_protocol, link));
  }

  /// Выбираем протокол при вставке ссылки с узнаваемой схемой.
  void _onLinkChanged(String value) {
    final link = value.trimLeft().toLowerCase();
    if (link.startsWith('dns://') || link.startsWith('lalunesub:')) {
      if (_protocol != 'LaLuneSUB') setState(() => _protocol = 'LaLuneSUB');
      return;
    }
    if (link.startsWith('soar://')) {
      if (_protocol != 'Soar') setState(() => _protocol = 'Soar');
      return;
    }
    if (link.startsWith('tots://')) {
      if (_protocol != 'ToTS') setState(() => _protocol = 'ToTS');
      return;
    }
    if (link.startsWith('jorey://')) {
      if (_protocol != 'Jorey') setState(() => _protocol = 'Jorey');
      return;
    }
    if (link.startsWith('rovs://') &&
        protocolsForCurrentPlatform().contains('RoVS')) {
      setState(() => _protocol = 'RoVS');
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    return GlassAlertDialog(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: Colors.white.withOpacity(0.1)),
      ),
      title: const Text('Добавить профиль'),
      titlePadding: keyboardVisible
          ? const EdgeInsets.fromLTRB(24, 12, 24, 4)
          : null,
      contentPadding: keyboardVisible
          ? const EdgeInsets.fromLTRB(24, 4, 24, 4)
          : null,
      actionsPadding: keyboardVisible
          ? const EdgeInsets.fromLTRB(8, 0, 8, 4)
          : null,
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Протокол',
                style: TextStyle(fontSize: 12, color: Colors.white70),
              ),
              const SizedBox(height: 6),
              GlassSelectField(
                lightweightDialog: widget.lightweight,
                value: _protocol,
                items: protocolsForCurrentPlatform(),
                title: 'Протокол',
                trailingBuilder: (context, value) {
                  if (value != 'CSQTT 2.5.1') return null;
                  return IconButton(
                    tooltip: 'Предупреждение о CSQTT 2.5.1',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    onPressed: () => Toast.show(
                      context,
                      'CSQTT 2.5.1: возможны проблемы с DTLS, совместимостью соединения и стабильностью туннеля. Если подключение не работает, попробуйте CSQTT 2.1.9.',
                      duration: const Duration(seconds: 5),
                    ),
                    icon: const Icon(
                      Icons.warning_amber_rounded,
                      color: Color(0xFFE5484D),
                      size: 19,
                    ),
                  );
                },
                onChanged: (value) {
                  if (mounted) setState(() => _protocol = value);
                },
              ),
              const SizedBox(height: 14),
              const Text(
                'Ссылка',
                style: TextStyle(fontSize: 12, color: Colors.white70),
              ),
              const SizedBox(height: 6),
              TextField(
                key: _linkKey,
                controller: _linkController,
                focusNode: _linkFocus,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                smartDashesType: SmartDashesType.disabled,
                smartQuotesType: SmartQuotesType.disabled,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _save(),
                onChanged: _onLinkChanged,
                maxLines: 4,
                minLines: keyboardVisible ? 1 : 2,
                style: const TextStyle(fontSize: 13),
                decoration: InputDecoration(
                  hintText: _placeholderFor(_protocol),
                  hintStyle: TextStyle(
                    fontSize: 12,
                    color: Colors.white.withOpacity(0.35),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context, rootNavigator: true).pop(),
          child: const Text('Отмена'),
        ),
        ElevatedButton(onPressed: _save, child: const Text('Сохранить')),
      ],
    );
  }
}
