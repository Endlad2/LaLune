// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../api/release_updates.dart';
import '../models/update_info.dart';

final releaseUpdatesProvider = Provider<ReleaseUpdates>((ref) {
  final client = http.Client();
  ref.onDispose(client.close);
  return ReleaseUpdates(client);
});

final updateCheckProvider =
    FutureProvider<({String latestTag, UpdateInfo? update})>((ref) {
      return ref.watch(releaseUpdatesProvider).check();
    });
