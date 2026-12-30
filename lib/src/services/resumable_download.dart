import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

/// 续传下载过程中的一次进度快照。
class ResumableDownloadProgress {
  const ResumableDownloadProgress({
    required this.receivedBytes,
    required this.totalBytes,
    required this.resumed,
    this.etag,
    this.lastModified,
  });

  /// 临时文件当前长度，包含续传前已有的部分。
  final int receivedBytes;

  /// 服务端报告的完整长度，未知时为 -1。
  final int totalBytes;

  /// 本次请求是否从已有临时文件继续。
  final bool resumed;

  /// 响应中的资源校验器，供下次续传作为 If-Range 发送。
  final String? etag;
  final String? lastModified;
}

/// `Content-Range: bytes 100-643/7430`
class ContentRange {
  const ContentRange({
    required this.start,
    required this.end,
    required this.total,
  });

  /// 起始字节（含）。
  final int start;

  /// 结束字节（含）。
  final int end;

  /// 完整长度，服务端返回 `*` 时为 -1。
  final int total;

  static final RegExp _pattern = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );

  static ContentRange? parse(String? header) {
    if (header == null) return null;
    final match = _pattern.firstMatch(header.trim());
    if (match == null) return null;
    return ContentRange(
      start: int.parse(match.group(1)!),
      end: int.parse(match.group(2)!),
      total: match.group(3) == '*' ? -1 : int.parse(match.group(3)!),
    );
  }
}

/// 支持 HTTP Range 断点续传的单文件下载。
///
/// 临时文件已有内容时携带 `Range`（以及已知的 `If-Range`）继续下载；服务端
/// 不按请求返回续传内容时自动从头重新下载。失败或取消时保留临时文件，供下次
/// 续传使用。
class ResumableDownloader {
  ResumableDownloader(this._dio);

  final Dio _dio;

  /// A broken mobile connection should not turn a large download into a
  /// manual retry. Each retry re-reads the temporary file and therefore sends
  /// a Range request for exactly the bytes that are already on disk.
  static const int maxTransientAttempts = 3;

  static const int statusPartialContent = 206;
  static const int statusRequestedRangeNotSatisfiable = 416;

  static const Set<String> _contentCodings = {
    'gzip',
    'deflate',
    'br',
    'compress',
  };

  Future<ResumableDownloadProgress> download({
    required String url,
    required File tempFile,
    Options? options,
    CancelToken? cancelToken,
    String? etag,
    String? lastModified,
    required void Function(ResumableDownloadProgress progress) onProgress,
  }) async {
    var currentEtag = etag;
    var currentLastModified = lastModified;
    DioException? lastException;

    for (var attempt = 1; attempt <= maxTransientAttempts; attempt++) {
      try {
        final result = await _downloadOnce(
          url: url,
          tempFile: tempFile,
          options: options,
          cancelToken: cancelToken,
          etag: currentEtag,
          lastModified: currentLastModified,
          onProgress: (progress) {
            currentEtag = progress.etag ?? currentEtag;
            currentLastModified = progress.lastModified ?? currentLastModified;
            onProgress(progress);
          },
        );
        return result;
      } on DioException catch (error) {
        if (!_isRetryable(error) ||
            attempt == maxTransientAttempts ||
            cancelToken?.isCancelled == true) {
          rethrow;
        }
        lastException = error;
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
    }

    // The loop either returns or rethrows. Keep this guard for analyzers and
    // for a future change to the retry policy.
    throw lastException ?? StateError('download retry loop ended unexpectedly');
  }

  Future<ResumableDownloadProgress> _downloadOnce({
    required String url,
    required File tempFile,
    Options? options,
    CancelToken? cancelToken,
    String? etag,
    String? lastModified,
    required void Function(ResumableDownloadProgress progress) onProgress,
  }) async {
    var existingBytes = 0;
    if (await tempFile.exists()) {
      existingBytes = await tempFile.length();
    }

    var response = await _request(
      url,
      options: options,
      cancelToken: cancelToken,
      resumeFrom: existingBytes,
      etag: etag,
      lastModified: lastModified,
      acceptRangeNotSatisfiable: true,
    );

    if (existingBytes > 0) {
      final range = ContentRange.parse(
        response.headers.value(HttpHeaders.contentRangeHeader),
      );
      final status = response.statusCode ?? 0;
      final servesResume =
          status == statusPartialContent &&
          range != null &&
          range.start == existingBytes;
      // 200 是服务端对 Range 请求返回的完整内容（不支持续传，或 If-Range 校验
      // 失败），直接用它从头覆盖临时文件。416 和起点不一致的 206 用不上，
      // 改为不带 Range 的完整请求。
      if (!servesResume && status != HttpStatus.ok) {
        await _discard(response);
        response = await _request(
          url,
          options: options,
          cancelToken: cancelToken,
        );
      }
    }

    final resumed =
        existingBytes > 0 && response.statusCode == statusPartialContent;
    var received = resumed ? existingBytes : 0;
    var total = _declaredLength(response.headers);
    if (resumed) {
      final range = ContentRange.parse(
        response.headers.value(HttpHeaders.contentRangeHeader),
      );
      if (range != null && range.total >= 0) total = range.total;
    }

    final responseEtag = response.headers.value(HttpHeaders.etagHeader);
    final responseLastModified = response.headers.value(
      HttpHeaders.lastModifiedHeader,
    );

    void notify() => onProgress(
      ResumableDownloadProgress(
        receivedBytes: received,
        totalBytes: total,
        resumed: resumed,
        etag: responseEtag,
        lastModified: responseLastModified,
      ),
    );

    notify();
    try {
      final raf = await tempFile.open(
        mode: resumed ? FileMode.append : FileMode.write,
      );
      try {
        await for (final chunk in response.data!.stream) {
          received += chunk.length;
          await raf.writeFrom(chunk);
          notify();
        }
        await raf.flush();
      } finally {
        await raf.close();
      }
    } catch (_) {
      // 本次从零开始且尚未写入任何字节时，不留空的临时文件。
      if (!resumed && received == 0 && await tempFile.exists()) {
        await tempFile.delete().catchError((_) => tempFile);
      }
      rethrow;
    }
    notify();
    return ResumableDownloadProgress(
      receivedBytes: received,
      totalBytes: total,
      resumed: resumed,
      etag: responseEtag,
      lastModified: responseLastModified,
    );
  }

  static bool _isRetryable(DioException error) {
    if (error.type == DioExceptionType.cancel) return false;
    if (error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.sendTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.connectionError) {
      return true;
    }
    // Android's HttpClient reports a peer closing a streaming response as an
    // `unknown` DioException. It is still a transient transport failure.
    return error.type == DioExceptionType.unknown &&
        (error.error is IOException || error.message == null);
  }

  Future<Response<ResponseBody>> _request(
    String url, {
    Options? options,
    CancelToken? cancelToken,
    int resumeFrom = 0,
    String? etag,
    String? lastModified,
    bool acceptRangeNotSatisfiable = false,
  }) {
    final headers = <String, dynamic>{...?options?.headers};
    // Range 针对的是编码后的字节，禁止压缩才能保证拼接正确。这个值
    // 必须覆盖调用方的默认 headers，否则拼接压缩响应会损坏文件。
    headers[HttpHeaders.acceptEncodingHeader] = 'identity';
    if (resumeFrom > 0) {
      headers[HttpHeaders.rangeHeader] = 'bytes=$resumeFrom-';
      // 暂停期间资源被替换时，服务端会改为返回完整内容。
      final validator = (etag != null && etag.isNotEmpty) ? etag : lastModified;
      if (validator != null && validator.isNotEmpty) {
        headers[HttpHeaders.ifRangeHeader] = validator;
      }
    }
    final merged = (options ?? Options()).copyWith(
      responseType: ResponseType.stream,
      headers: headers,
      validateStatus: acceptRangeNotSatisfiable
          ? (status) =>
                status != null &&
                ((status >= 200 && status < 300) ||
                    status == statusRequestedRangeNotSatisfiable)
          : null,
    );
    return _dio.get<ResponseBody>(
      url,
      cancelToken: cancelToken,
      options: merged,
    );
  }

  static int _declaredLength(Headers headers) {
    final encoding = headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null &&
        _contentCodings.contains(encoding.trim().toLowerCase())) {
      return -1;
    }
    return int.tryParse(headers.value(HttpHeaders.contentLengthHeader) ?? '') ??
        -1;
  }

  /// 放弃一个不再使用的流式响应，尽快归还连接而不读取正文。
  static Future<void> _discard(Response<ResponseBody> response) async {
    final subscription = response.data?.stream.listen((_) {});
    await subscription?.cancel();
  }
}
