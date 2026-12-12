// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/update_info.dart';
import 'glass_dialog.dart';
import 'point_dialog.dart';
import 'toast.dart';

Future<void> showReleaseUpdate(
  BuildContext context,
  UpdateInfo update, {
  Future<bool> Function(Uri)? openRelease,
}) async {
  final open = await showPointDialog<bool>(
    context: context,
    builder:
        (context) => GlassAlertDialog(
          scrollable: true,
          title: Text('Доступно обновление: ${update.name}'),
          content: SizedBox(
            width: 460,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!update.name.contains(update.tag)) Text(update.tag),
                const Text(
                  'Что нового',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  update.changelog.isEmpty
                      ? 'Список изменений не опубликован.'
                      : update.changelog,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Позже'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(context, true),
              icon: const Icon(Icons.open_in_new),
              label: const Text('Открыть релиз'),
            ),
          ],
        ),
  );
  if (open != true || !context.mounted) return;
  try {
    final ok =
        await (openRelease?.call(update.url) ??
            launchUrl(update.url, mode: LaunchMode.externalApplication));
    if (ok) return;
  } catch (_) {
    // Let the user open the verified project link manually.
  }
  await Clipboard.setData(ClipboardData(text: update.url.toString()));
  if (context.mounted) Toast.show(context, 'Ссылка на релиз скопирована');
}
