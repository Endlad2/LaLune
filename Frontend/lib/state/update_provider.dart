// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../api/release_updates.dart';
import '../api/release_install.dart';
import '../models/update_info.dart';

final releaseUpdatesProvider = FutureProvider<ReleaseUpdates>((ref) async {
  final client = http.Client();
  ref.onDispose(client.close);
  final name = await ReleaseInstall.preferredAssetName();
  return ReleaseUpdates(
    client,
    acceptAssets:
        name != null
            ? (assets) => ReleaseInstall.matchingAsset(assets, name) != null
            : Platform.isIOS
            ? (assets) => assets.containsKey('LaLune.ipa')
            : null,
  );
});

final updateCheckProvider =
    FutureProvider<({String latestTag, UpdateInfo? update})>((ref) async {
      final updates = await ref.watch(releaseUpdatesProvider.future);
      return updates.check();
    });
