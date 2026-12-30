import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/download_service.dart';

/// 下载设置的 UI 层状态；持久化和调度都在 [DownloadService] 中。
class DownloadSettings {
  const DownloadSettings({required this.maxConcurrentDownloads});

  /// 同时下载的任务数上限，0 表示不限制。
  final int maxConcurrentDownloads;
}

class DownloadSettingsNotifier extends StateNotifier<DownloadSettings> {
  DownloadSettingsNotifier()
    : super(
        DownloadSettings(
          maxConcurrentDownloads:
              DownloadService.instance.maxConcurrentDownloads,
        ),
      );

  Future<void> setMaxConcurrentDownloads(int value) async {
    state = DownloadSettings(maxConcurrentDownloads: value);
    await DownloadService.instance.setMaxConcurrentDownloads(value);
  }
}

final downloadSettingsProvider =
    StateNotifierProvider<DownloadSettingsNotifier, DownloadSettings>(
      (ref) => DownloadSettingsNotifier(),
    );
