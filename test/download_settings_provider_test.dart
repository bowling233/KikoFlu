import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/providers/download_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kiko-download-settings-');
    Hive.init('${tmp.path}/hive');
    SharedPreferences.setMockInitialValues({});
    await StorageService.init();
  });

  tearDown(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  test('defaults to the built-in limit when nothing is stored', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(
      container.read(downloadSettingsProvider).maxConcurrentDownloads,
      DownloadService.defaultMaxConcurrentDownloads,
    );
  });

  test('picking a value updates the service and persists it', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container
        .read(downloadSettingsProvider.notifier)
        .setMaxConcurrentDownloads(3);

    expect(container.read(downloadSettingsProvider).maxConcurrentDownloads, 3);
    expect(DownloadService.instance.maxConcurrentDownloads, 3);
    expect(
      (await StorageService.getPrefs()).getInt(
        DownloadService.maxConcurrentDownloadsKey,
      ),
      3,
    );

    await container
        .read(downloadSettingsProvider.notifier)
        .setMaxConcurrentDownloads(0);
    expect(DownloadService.instance.maxConcurrentDownloads, 0);
    await StorageService.remove(DownloadService.maxConcurrentDownloadsKey);
  });
}
