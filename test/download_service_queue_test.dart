import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 记录并发数并支持 Range 的本地文件服务。
class _TrackingServer {
  _TrackingServer._(this._server);

  static const int size = 48 * 1024;
  final HttpServer _server;
  final Map<String, List<int>> _contents = {};
  int active = 0;
  int maxActive = 0;
  int chunkSize = 8 * 1024;
  Duration chunkDelay = const Duration(milliseconds: 2);
  final List<(String, String?)> rangeRequests = [];

  static Future<_TrackingServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final tracking = _TrackingServer._(server);
    server.listen(tracking._handle);
    return tracking;
  }

  String urlFor(String name) =>
      'http://${_server.address.host}:${_server.port}/$name';

  List<int> contentOf(String name) => _contents.putIfAbsent(
    name,
    () => List<int>.generate(size, (i) => (i + name.length * 13) & 0xff),
  );

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final name = request.uri.path.substring(1);
    final content = contentOf(name);
    final response = request.response;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      var start = 0;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        rangeRequests.add((name, range));
        start = int.parse(range.substring('bytes='.length, range.indexOf('-')));
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${content.length - 1}/${content.length}',
        );
      }
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        content.length - start,
      );
      response.headers.set(
        HttpHeaders.lastModifiedHeader,
        'Wed, 23 Dec 2026 11:20:16 GMT',
      );
      for (var offset = start; offset < content.length; offset += chunkSize) {
        final end = (offset + chunkSize < content.length)
            ? offset + chunkSize
            : content.length;
        // 不等待 flush：客户端取消后不再读取，等待写入会永久阻塞。
        response.add(content.sublist(offset, end));
        if (chunkDelay > Duration.zero) {
          await Future<void>.delayed(chunkDelay);
        }
      }
      await response.close();
    } finally {
      active--;
    }
  }
}

Future<void> waitFor(
  FutureOr<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  // 不初始化 TestWidgetsFlutterBinding：它会用返回 400 的假 HttpClient 替换真实网络。
  final service = DownloadService.instance;
  late Directory tmp;
  late String root;
  late _TrackingServer server;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kiko-queue-');
    Hive.init('${tmp.path}/hive');
    root = '${tmp.path}/root';
    SharedPreferences.setMockInitialValues({
      'custom_download_path': root,
      // 单例的任务列表只在有存储内容时才会重建，显式清空避免跨用例泄漏。
      'download_tasks': '[]',
    });
    await StorageService.init();
    // 作品目录只会非递归地创建，下载根目录需要事先存在。
    await Directory(root).create(recursive: true);
    await service.initialize();
    DownloadService.saveInterval = const Duration(milliseconds: 50);
    server = await _TrackingServer.start();
  });

  tearDown(() async {
    await server.stop();
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  String describeTasks() => service.tasks
      .map(
        (t) =>
            '${t.fileName}:${t.status.name}:${t.downloadedBytes}:${t.error ?? ""}',
      )
      .join(' | ');

  Future<void> waitUntil(FutureOr<bool> Function() condition) async {
    try {
      await waitFor(condition);
    } on TimeoutException {
      fail(
        'timed out; server active=${server.active} max=${server.maxActive}; tasks: ${describeTasks()}',
      );
    }
  }

  Future<void> add(int index, {int? workId}) => service.addTask(
    workId: workId ?? 1,
    workTitle: 'work',
    fileName: 'file$index.bin',
    downloadUrl: server.urlFor('file$index.bin'),
    requestOwner: 'owner',
    hash: null,
    totalBytes: _TrackingServer.size,
  );

  Future<void> addMany(int count) =>
      Future.wait([for (var i = 0; i < count; i++) add(i)]);

  Future<void> waitAllCompleted() async {
    await waitUntil(
      () =>
          service.tasks.isNotEmpty &&
          service.tasks.every((t) => t.status == DownloadStatus.completed),
    );
    // 任务状态先于 _finishDownload 的收尾更新，再等调度器回到空闲。
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  Future<List<DownloadTask>> persistedTasks() async {
    final raw = (await StorageService.getPrefs()).getString('download_tasks');
    return (jsonDecode(raw!) as List)
        .map((e) => DownloadTask.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  test('the concurrency limit caps simultaneous requests', () async {
    await service.setMaxConcurrentDownloads(2);
    await addMany(6);

    await waitAllCompleted();
    expect(server.maxActive, 2);
    expect(service.tasks, hasLength(6));
    for (final task in service.tasks) {
      expect(
        await File('$root/1/${task.fileName}').readAsBytes(),
        server.contentOf('file${task.fileName.substring(4)}'),
      );
    }
  });

  test('without a setting the mobile-safe default applies', () async {
    expect(
      service.maxConcurrentDownloads,
      DownloadService.defaultMaxConcurrentDownloads,
    );
    await addMany(25);

    await waitAllCompleted();
    expect(server.maxActive, DownloadService.defaultMaxConcurrentDownloads);
  });

  test('zero means unlimited', () async {
    await service.setMaxConcurrentDownloads(0);
    await addMany(25);

    await waitAllCompleted();
    expect(server.maxActive, 25);
  });

  test('raising the limit starts waiting tasks immediately', () async {
    server.chunkDelay = const Duration(milliseconds: 40);
    await service.setMaxConcurrentDownloads(1);
    await addMany(3);
    await waitUntil(() => server.active == 1);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(server.maxActive, 1);

    await service.setMaxConcurrentDownloads(3);
    await waitAllCompleted();
    expect(server.maxActive, 3);
  });

  test('lowering the limit does not cancel running downloads', () async {
    await service.setMaxConcurrentDownloads(3);
    server.chunkDelay = const Duration(milliseconds: 10);
    await addMany(6);
    await waitUntil(() => server.active == 3);

    await service.setMaxConcurrentDownloads(1);
    await waitAllCompleted();
    expect(server.maxActive, 3);
    expect(
      service.tasks.every((t) => t.status == DownloadStatus.completed),
      isTrue,
    );
  });

  test('a corrupt negative value falls back to the default', () async {
    await StorageService.setInt(DownloadService.maxConcurrentDownloadsKey, -1);
    expect(
      service.maxConcurrentDownloads,
      DownloadService.defaultMaxConcurrentDownloads,
    );
  });

  test(
    'startup restores progress from the temp file and resume continues it',
    () async {
      const existing = 20 * 1024 + 5;
      final content = server.contentOf('file0.bin');
      final workDir = await Directory('$root/1').create(recursive: true);
      await File(
        '${workDir.path}/file0.bin.downloading',
      ).writeAsBytes(content.sublist(0, existing));
      final stale = DownloadTask(
        id: '1:path:file0.bin',
        workId: 1,
        workTitle: 'work',
        fileName: 'file0.bin',
        downloadUrl: server.urlFor('file0.bin'),
        requestOwner: 'owner',
        totalBytes: _TrackingServer.size,
        downloadedBytes: 1,
        status: DownloadStatus.paused,
        createdAt: DateTime.now(),
      );
      await StorageService.setString(
        'download_tasks',
        jsonEncode([stale.toJson()]),
      );
      await service.initialize();
      expect(service.tasks.single.downloadedBytes, existing);

      await service.resumeTask(service.tasks.single.id);
      await waitAllCompleted();

      expect(server.rangeRequests, [('file0.bin', 'bytes=$existing-')]);
      expect(await File('${workDir.path}/file0.bin').readAsBytes(), content);
      expect(
        await File('${workDir.path}/file0.bin.downloading').exists(),
        isFalse,
      );
      final done = service.tasks.single;
      expect(done.status, DownloadStatus.completed);
      expect(done.downloadedBytes, _TrackingServer.size);
      expect(done.lastModified, isNotNull);
    },
  );

  test('pausing keeps the partial file for a later resume', () async {
    // 内存进度每 500ms 才更新一次，整个下载要明显长于这个间隔才能在中途暂停。
    server.chunkSize = 1024;
    server.chunkDelay = const Duration(milliseconds: 20);
    await add(0);
    final id = service.tasks.single.id;
    await waitUntil(() => service.tasks.single.downloadedBytes >= 8 * 1024);

    await service.pauseTask(id);
    await waitUntil(() => service.tasks.single.status == DownloadStatus.paused);
    await waitUntil(() => server.active == 0);
    final temp = File('$root/1/file0.bin.downloading');
    final partial = await temp.length();
    expect(partial, greaterThan(0));
    expect(partial, lessThan(_TrackingServer.size));

    server.chunkDelay = Duration.zero;
    await service.resumeTask(id);
    await waitAllCompleted();
    expect(server.rangeRequests, [('file0.bin', 'bytes=$partial-')]);
    expect(
      await File('$root/1/file0.bin').readAsBytes(),
      server.contentOf('file0.bin'),
    );
  });

  test('deleting a paused task removes its temp file', () async {
    final workDir = await Directory('$root/1').create(recursive: true);
    final temp = await File(
      '${workDir.path}/gone.bin.downloading',
    ).writeAsBytes([1, 2, 3]);
    final task = DownloadTask(
      id: '1:path:gone.bin',
      workId: 1,
      workTitle: 'work',
      fileName: 'gone.bin',
      downloadUrl: server.urlFor('gone.bin'),
      status: DownloadStatus.paused,
      createdAt: DateTime.now(),
    );
    await StorageService.setString(
      'download_tasks',
      jsonEncode([task.toJson()]),
    );
    await service.initialize();

    await service.deleteTask(task.id);

    expect(await temp.exists(), isFalse);
    expect(service.tasks, isEmpty);
  });

  test(
    'progress is persisted periodically while downloads are running',
    () async {
      server.chunkSize = 1024;
      server.chunkDelay = const Duration(milliseconds: 40);
      await add(0);

      // 内存里的进度每 500ms 才更新一次，落盘紧随其后；期间下载必须仍在进行。
      await waitUntil(
        () async => (await persistedTasks()).single.downloadedBytes > 0,
      );
      final running = service.tasks.single;
      expect(running.status, DownloadStatus.downloading);
      final saved = (await persistedTasks()).single;
      expect(saved.downloadedBytes, lessThanOrEqualTo(running.downloadedBytes));

      await waitAllCompleted();
      expect((await persistedTasks()).single.status, DownloadStatus.completed);
    },
  );
}
