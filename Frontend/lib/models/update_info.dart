// SPDX-License-Identifier: Apache-2.0

class UpdateInfo {
  const UpdateInfo({
    required this.tag,
    required this.name,
    required this.changelog,
    required this.url,
    required this.publishedAt,
  });

  final String tag;
  final String name;
  final String changelog;
  final Uri url;
  final DateTime publishedAt;
}
