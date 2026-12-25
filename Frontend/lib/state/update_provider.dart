// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../api/release_updates.dart';
import '../models/update_info.dart';
import 'settings_notifier.dart';

final releaseUpdatesProvider = FutureProvider<ReleaseUpdates>((ref) async {
  final client = http.Client();
  ref.onDispose(client.close);
  final preview = ref.watch(
    settingsProvider.select((state) => state.data.previewUpdates),
  );
  return ReleaseUpdates(client, includePreviews: preview);
});

final updateCheckProvider =
    FutureProvider<({String latestTag, UpdateInfo? update})>((ref) async {
      final updates = await ref.watch(releaseUpdatesProvider.future);
      return updates.check();
    });
