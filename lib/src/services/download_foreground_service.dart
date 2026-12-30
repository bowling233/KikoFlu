import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'log_service.dart';

/// 下载期间通过 Android 前台服务保活，其他平台为空操作。
///
/// 没有前台服务的后台进程被系统视为 cached 进程：CPU 稍多就会以
/// "excessive cpu" 被杀。下载进行期间持有 dataSync 前台服务可以避免这一点。
class DownloadForegroundService {
  DownloadForegroundService({MethodChannel? channel})
    : _channel =
          channel ??
          const MethodChannel('com.meteor.kikoeruflutter/download_foreground') {
    // 其他平台没有原生实现，也就不注册回调。
    if (channel != null || isSupported) {
      _channel.setMethodCallHandler(_handleCall);
    }
  }

  final MethodChannel _channel;
  final _log = LogService.instance;

  /// 系统终止前台服务时回调（Android 15+ 对 dataSync 有时长上限）。
  void Function()? onTimeout;

  bool get isSupported => Platform.isAndroid;

  Future<Object?> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'onTimeout':
        onTimeout?.call();
        return null;
      default:
        throw MissingPluginException('未知方法: ${call.method}');
    }
  }

  Future<void> start({
    required int count,
    required int receivedBytes,
    required int totalBytes,
  }) => _invoke('start', {
    'count': count,
    'receivedBytes': receivedBytes,
    'totalBytes': totalBytes,
  });

  Future<void> update({
    required int count,
    required int receivedBytes,
    required int totalBytes,
  }) => _invoke('update', {
    'count': count,
    'receivedBytes': receivedBytes,
    'totalBytes': totalBytes,
  });

  Future<void> stop() => _invoke('stop', null);

  Future<void> _invoke(String method, Map<String, Object?>? arguments) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } catch (e) {
      // 保活失败不影响下载本身，只记录。
      _log.warning('下载前台服务调用失败: $method, $e', tag: 'Download');
    }
  }
}
