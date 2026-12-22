import 'dart:io';

import 'package:flutter/services.dart';

/// Metadata returned when importing a PDF file.
class PdfInspectResult {
  const PdfInspectResult({required this.pageCount, required this.coverSaved});

  final int pageCount;
  final bool coverSaved;
}

/// Handle returned after opening a PDF document natively.
class PdfOpenResult {
  const PdfOpenResult({required this.docId, required this.pageCount});

  final String docId;
  final int pageCount;
}

/// Rendered JPEG page image returned by Android `PdfRenderer`.
class PdfRenderedPage {
  const PdfRenderedPage({
    required this.bytes,
    required this.width,
    required this.height,
    required this.pageWidthPt,
    required this.pageHeightPt,
  });

  final Uint8List bytes;
  final int width;
  final int height;
  final int pageWidthPt;
  final int pageHeightPt;

  double get aspectRatio => height > 0 ? width / height : 0.7;
}

/// Zero-bloat native Android PDF rendering bridge (`sakuraread/pdf_engine`).
class PdfEngine {
  PdfEngine._();

  static const MethodChannel _channel = MethodChannel('sakuraread/pdf_engine');

  static bool get isAvailable =>
      Platform.isAndroid && Platform.environment['FLUTTER_TEST'] != 'true';

  /// Reads page count and optionally extracts page 0 JPEG cover to [coverOutPath].
  static Future<PdfInspectResult?> inspect(
    String path, {
    String? coverOutPath,
  }) async {
    if (!isAvailable) return null;
    final res = await _channel.invokeMapMethod<String, dynamic>('inspect', {
      'path': path,
      'coverOutPath': coverOutPath,
    });
    if (res == null) return null;
    return PdfInspectResult(
      pageCount: (res['pageCount'] as num?)?.toInt() ?? 0,
      coverSaved: res['coverSaved'] == true,
    );
  }

  /// Opens a PDF document on disk and returns a handle for streaming page renders.
  static Future<PdfOpenResult?> openDocument(String path) async {
    if (!isAvailable) return null;
    final res = await _channel.invokeMapMethod<String, dynamic>(
      'openDocument',
      {'path': path},
    );
    if (res == null) return null;
    final docId = res['docId']?.toString() ?? '';
    final pageCount = (res['pageCount'] as num?)?.toInt() ?? 0;
    if (docId.isEmpty || pageCount <= 0) return null;
    return PdfOpenResult(docId: docId, pageCount: pageCount);
  }

  /// Renders a single PDF page to compressed JPEG bytes at [targetWidth] px.
  static Future<PdfRenderedPage?> renderPage({
    required String docId,
    required int pageIndex,
    int targetWidth = 1080,
    int quality = 86,
  }) async {
    if (!isAvailable) return null;
    final res = await _channel.invokeMapMethod<String, dynamic>('renderPage', {
      'docId': docId,
      'pageIndex': pageIndex,
      'targetWidth': targetWidth,
      'quality': quality,
    });
    if (res == null) return null;
    final bytes = res['bytes'] as Uint8List?;
    if (bytes == null || bytes.isEmpty) return null;
    return PdfRenderedPage(
      bytes: bytes,
      width: (res['width'] as num?)?.toInt() ?? targetWidth,
      height: (res['height'] as num?)?.toInt() ?? targetWidth,
      pageWidthPt: (res['pageWidthPt'] as num?)?.toInt() ?? 1,
      pageHeightPt: (res['pageHeightPt'] as num?)?.toInt() ?? 1,
    );
  }

  /// Releases the native `PdfRenderer` and `ParcelFileDescriptor` handle.
  static Future<void> closeDocument(String docId) async {
    if (!isAvailable || docId.isEmpty) return;
    try {
      await _channel.invokeMethod<bool>('closeDocument', {'docId': docId});
    } catch (_) {}
  }
}
