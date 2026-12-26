final RegExp _linkInTextRe = RegExp(
  r"(?:legado|yuedu|https?)://[A-Za-z0-9\-._~:/?#\[\]@!$&()*+,;=%]+",
  caseSensitive: false,
);
final RegExp _trailingPunctRe = RegExp(r'[.,;!?)\]]+$');

/// Extract and normalize a JSON subscription URL from plain URL, mixed text,
/// or interoperable `legado://` / `yuedu://` import links.
String subscriptionUrl(String input) {
  final raw = input.trim();
  final match = _linkInTextRe.firstMatch(raw);
  final candidate = (match?.group(0) ?? raw).replaceFirst(_trailingPunctRe, '');
  var uri = Uri.tryParse(candidate);
  final scheme = uri?.scheme.toLowerCase();
  final host = uri?.host.toLowerCase();
  final path = uri?.path.toLowerCase() ?? '';
  final isLegadoImport =
      scheme == 'legado' &&
      host == 'import' &&
      (path == '/booksource' || path == '/booksources');
  final isYueduImport =
      scheme == 'yuedu' &&
      ((host == 'import' &&
              (path == '/booksource' || path == '/booksources')) ||
          (host == 'booksource' && path == '/importonline'));
  if (isLegadoImport || isYueduImport) {
    final target =
        uri!.queryParameters['src'] ?? uri.queryParameters['url'] ?? '';
    uri = Uri.tryParse(target.trim());
  }
  final finalScheme = uri?.scheme.toLowerCase();
  if (uri == null ||
      (finalScheme != 'http' && finalScheme != 'https') ||
      uri.host.isEmpty) {
    throw const FormatException(
      '请输入 HTTP(S) 书源订阅地址或 legado:// / yuedu:// 导入链接',
    );
  }
  return uri.toString();
}

/// Whether [input] looks like a subscription link (plain URL, mixed text with
/// URL, or `legado://` / `yuedu://` scheme) rather than raw JSON.
bool looksLikeSubscriptionLink(String input) {
  final trimmed = input.trim().replaceFirst('\uFEFF', '');
  if (trimmed.isEmpty || trimmed.startsWith('{') || trimmed.startsWith('[')) {
    return false;
  }
  try {
    subscriptionUrl(trimmed);
    return true;
  } catch (_) {
    return false;
  }
}
