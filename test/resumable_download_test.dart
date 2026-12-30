import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/resumable_download.dart';

/// 支持 Range 的本地文件服务，可切换为忽略 Range 或返回 416。
class _FileServer {
  _FileServer(this.content);

  final List<int> content;
  final List<HttpRequest> requests = [];
  bool honorRange = true;
  bool alwaysRangeNotSatisfiable = false;
  int? forcedStatus;
  bool abortAfterHeaders = false;
  int chunkSize = 64 * 1024;
  Duration chunkDelay = Duration.zero;

  late HttpServer _server;

  String get url => 'http://${_server.address.host}:${_server.port}/file.bin';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    requests.add(request);
    final response = request.response;
    if (forcedStatus != null) {
      response.statusCode = forcedStatus!;
      await response.close();
      return;
    }
    if (abortAfterHeaders) {
      response.statusCode = HttpStatus.ok;
      response.headers.set(HttpHeaders.contentLengthHeader, content.length);
      await response.flush();
      final socket = await response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    int start = 0;
    if (range != null && honorRange) {
      start = int.parse(range.substring('bytes='.length, range.indexOf('-')));
      if (alwaysRangeNotSatisfiable || start >= content.length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${content.length}',
        );
        await response.close();
        return;
      }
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
      response.add(content.sublist(offset, end));
      if (chunkDelay > Duration.zero) await Future<void>.delayed(chunkDelay);
    }
    await response.close();
  }
}

void main() {
  late Directory tmp;
  late _FileServer server;
  late Dio dio;
  late File tempFile;

  // 200 KiB，足够分成多个块。
  final content = List<int>.generate(200 * 1024, (i) => (i * 7 + 3) & 0xff);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kiko-resume-');
    server = _FileServer(content);
    await server.start();
    dio = Dio();
    tempFile = File('${tmp.path}/track.bin.downloading');
  });

  tearDown(() async {
    dio.close();
    await server.stop();
    await tmp.delete(recursive: true);
  });

  Future<ResumableDownloadProgress> run({
    CancelToken? cancelToken,
    String? etag,
    String? lastModified,
    required void Function(ResumableDownloadProgress) onProgress,
  }) {
    return ResumableDownloader(dio).download(
      url: server.url,
      tempFile: tempFile,
      cancelToken: cancelToken,
      etag: etag,
      lastModified: lastModified,
      onProgress: onProgress,
    );
  }

  test('parses Content-Range headers', () {
    final range = ContentRange.parse('bytes 100-643/7430');
    expect(range!.start, 100);
    expect(range.end, 643);
    expect(range.total, 7430);
    expect(ContentRange.parse('bytes 0-0/*')!.total, -1);
    expect(ContentRange.parse('bytes=a-b/c'), isNull);
    expect(ContentRange.parse(null), isNull);
  });

  test('fresh download writes the whole body without a Range header', () async {
    final snapshots = <ResumableDownloadProgress>[];
    final result = await run(onProgress: snapshots.add);

    expect(await tempFile.readAsBytes(), content);
    expect(result.receivedBytes, content.length);
    expect(result.totalBytes, content.length);
    expect(result.resumed, isFalse);
    expect(result.lastModified, 'Wed, 23 Dec 2026 11:20:16 GMT');
    expect(snapshots.first.receivedBytes, 0);
    expect(snapshots.last.receivedBytes, content.length);

    final request = server.requests.single;
    expect(request.headers.value(HttpHeaders.rangeHeader), isNull);
    expect(request.headers.value(HttpHeaders.acceptEncodingHeader), 'identity');
  });

  test(
    'an existing partial file is continued with Range and If-Range',
    () async {
      const existing = 100 * 1024 + 17;
      await tempFile.writeAsBytes(content.sublist(0, existing));
      final snapshots = <ResumableDownloadProgress>[];

      final result = await run(
        lastModified: 'Wed, 23 Dec 2026 11:20:16 GMT',
        onProgress: snapshots.add,
      );

      expect(await tempFile.readAsBytes(), content);
      expect(result.receivedBytes, content.length);
      expect(result.totalBytes, content.length);
      expect(result.resumed, isTrue);
      // 首个快照就带上已有长度，界面不会先跳回 0。
      expect(snapshots.first.receivedBytes, existing);
      expect(snapshots.first.resumed, isTrue);
      expect(snapshots.first.totalBytes, content.length);

      final request = server.requests.single;
      expect(
        request.headers.value(HttpHeaders.rangeHeader),
        'bytes=$existing-',
      );
      expect(
        request.headers.value(HttpHeaders.ifRangeHeader),
        'Wed, 23 Dec 2026 11:20:16 GMT',
      );
      expect(request.response.statusCode, HttpStatus.partialContent);
    },
  );

  test('If-Range prefers the ETag over Last-Modified', () async {
    await tempFile.writeAsBytes(content.sublist(0, 10));
    await run(
      etag: '"abc"',
      lastModified: 'Wed, 23 Dec 2026 11:20:16 GMT',
      onProgress: (_) {},
    );
    expect(
      server.requests.single.headers.value(HttpHeaders.ifRangeHeader),
      '"abc"',
    );
  });

  test('a server that ignores Range restarts the download from zero', () async {
    server.honorRange = false;
    // 临时文件内容与远端不一致，必须被整体覆盖而不是拼接。
    await tempFile.writeAsBytes(List<int>.filled(50 * 1024, 0xee));
    final snapshots = <ResumableDownloadProgress>[];

    final result = await run(onProgress: snapshots.add);

    expect(await tempFile.readAsBytes(), content);
    expect(result.resumed, isFalse);
    expect(snapshots.first.receivedBytes, 0);
    expect(
      server.requests.single.headers.value(HttpHeaders.rangeHeader),
      'bytes=${50 * 1024}-',
    );
  });

  test(
    '416 on an oversized partial file falls back to a full download',
    () async {
      await tempFile.writeAsBytes([...content, ...List<int>.filled(4096, 1)]);
      final result = await run(onProgress: (_) {});

      expect(await tempFile.readAsBytes(), content);
      expect(result.resumed, isFalse);
      expect(server.requests, hasLength(2));
      expect(
        server.requests.first.response.statusCode,
        HttpStatus.requestedRangeNotSatisfiable,
      );
      expect(
        server.requests.last.headers.value(HttpHeaders.rangeHeader),
        isNull,
      );
      expect(
        server.requests.last.headers.value(HttpHeaders.ifRangeHeader),
        isNull,
      );
    },
  );

  test(
    'cancelling keeps the bytes received so far and a retry resumes',
    () async {
      server.chunkSize = 8 * 1024;
      server.chunkDelay = const Duration(milliseconds: 5);
      final cancelToken = CancelToken();
      final firstSnapshots = <ResumableDownloadProgress>[];

      await expectLater(
        run(
          cancelToken: cancelToken,
          onProgress: (progress) {
            firstSnapshots.add(progress);
            if (progress.receivedBytes >= 64 * 1024) cancelToken.cancel();
          },
        ),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );

      final partialLength = await tempFile.length();
      expect(partialLength, firstSnapshots.last.receivedBytes);
      expect(partialLength, greaterThan(0));
      expect(partialLength, lessThan(content.length));
      expect(await tempFile.readAsBytes(), content.sublist(0, partialLength));

      server.chunkDelay = Duration.zero;
      final second = await run(onProgress: (_) {});
      expect(second.resumed, isTrue);
      expect(second.receivedBytes, content.length);
      expect(await tempFile.readAsBytes(), content);
      expect(
        server.requests.last.headers.value(HttpHeaders.rangeHeader),
        'bytes=$partialLength-',
      );
    },
  );

  test('a failed request leaves an existing partial file untouched', () async {
    const existing = 4096;
    await tempFile.writeAsBytes(content.sublist(0, existing));
    server.forcedStatus = HttpStatus.internalServerError;

    await expectLater(run(onProgress: (_) {}), throwsA(isA<DioException>()));

    expect(await tempFile.length(), existing);
    expect(await tempFile.readAsBytes(), content.sublist(0, existing));
  });

  test(
    'a fresh download that dies before its first byte leaves no temp file',
    () async {
      // 先给出 200 和 Content-Length，再直接断开连接。
      server.abortAfterHeaders = true;

      await expectLater(run(onProgress: (_) {}), throwsA(isA<DioException>()));
      expect(await tempFile.exists(), isFalse);
    },
  );
}
