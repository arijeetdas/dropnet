import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart' show rootBundle;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import '../../widgets/platform_logo.dart';
import '../platform/device_environment.dart';

/// Shared bounded PIN rate-limiter and expiring cookie-session store used by
/// both [WebServerService] and [TemporaryLinkShareService].
class WebPinSessionGuard {
  WebPinSessionGuard({
    this.cookieName = 'wsid',
    this.sessionTtl = const Duration(hours: 12),
    this.maxSessions = 256,
    this.maxFailedAttempts = 5,
    this.attemptWindow = const Duration(minutes: 2),
    this.lockoutDuration = const Duration(minutes: 1),
  });

  final String cookieName;
  final Duration sessionTtl;
  final int maxSessions;
  final int maxFailedAttempts;
  final Duration attemptWindow;
  final Duration lockoutDuration;

  final Random _random = Random.secure();
  final Map<String, DateTime> _sessions = {};
  final Map<String, ({int failures, DateTime firstFailureAt, DateTime? lockedUntil})>
      _attemptsByIp = {};

  void clear() {
    _sessions.clear();
    _attemptsByIp.clear();
  }

  bool isRateLimited(String remoteIp) {
    final now = DateTime.now();
    _pruneAttempts(now);
    final entry = _attemptsByIp[remoteIp];
    if (entry?.lockedUntil == null) return false;
    if (now.isBefore(entry!.lockedUntil!)) {
      return true;
    }
    _attemptsByIp.remove(remoteIp);
    return false;
  }

  void recordFailure(String remoteIp) {
    final now = DateTime.now();
    _pruneAttempts(now);
    final existing = _attemptsByIp[remoteIp];
    if (existing == null ||
        now.difference(existing.firstFailureAt) > attemptWindow) {
      if (_attemptsByIp.length >= 1024) {
        _attemptsByIp.remove(_attemptsByIp.keys.first);
      }
      _attemptsByIp[remoteIp] = (
        failures: 1,
        firstFailureAt: now,
        lockedUntil: null,
      );
      return;
    }
    final nextFailures = existing.failures + 1;
    final lockedUntil = nextFailures >= maxFailedAttempts
        ? now.add(lockoutDuration)
        : null;
    _attemptsByIp[remoteIp] = (
      failures: nextFailures,
      firstFailureAt: existing.firstFailureAt,
      lockedUntil: lockedUntil,
    );
  }

  void recordSuccess(String remoteIp) {
    _attemptsByIp.remove(remoteIp);
  }

  String createSession() {
    final now = DateTime.now();
    _pruneSessions(now);
    if (_sessions.length >= maxSessions) {
      _sessions.remove(_sessions.keys.first);
    }
    final bytes = List<int>.generate(24, (_) => _random.nextInt(256));
    final sid = base64Url.encode(bytes);
    _sessions[sid] = now.add(sessionTtl);
    return sid;
  }

  bool isValidSessionCookie(String cookieHeader) {
    final prefix = '$cookieName=';
    final now = DateTime.now();
    for (final segment in cookieHeader.split(';')) {
      final trimmed = segment.trim();
      if (!trimmed.startsWith(prefix)) continue;
      final sid = trimmed.substring(prefix.length);
      final expiry = _sessions[sid];
      if (expiry == null) return false;
      if (now.isAfter(expiry)) {
        _sessions.remove(sid);
        return false;
      }
      return true;
    }
    return false;
  }

  void _pruneSessions(DateTime now) {
    _sessions.removeWhere((_, expiry) => now.isAfter(expiry));
  }

  void _pruneAttempts(DateTime now) {
    _attemptsByIp.removeWhere((_, entry) {
      if (entry.lockedUntil != null) {
        return now.isAfter(entry.lockedUntil!);
      }
      return now.difference(entry.firstFailureAt) > attemptWindow;
    });
  }
}

/// Live browser notification hub (SSE + status probe) shared by both
/// [WebServerService] and [TemporaryLinkShareService] so open portal tabs
/// receive an immediate close/expiry popup before the HTTP socket tears down.
class WebPortalConnectionHub {
  WebPortalConnectionHub({required this.mode});

  /// Portal mode identifier (`'portal'` or `'share'`).
  final String mode;

  final Set<StreamController<List<int>>> _clients = {};
  Timer? _keepAliveTimer;
  bool _active = false;
  String? _closedReason;

  bool get isActive => _active;
  String? get closedReason => _closedReason;

  /// Marks the portal as open and clears any prior close reason.
  void markOpen() {
    _active = true;
    _closedReason = null;
  }

  /// Lightweight unauthenticated JSON status probe used as an SSE fallback.
  Response statusResponse() {
    return Response.ok(
      jsonEncode({
        'active': _active,
        'mode': mode,
        if (_closedReason != null) 'reason': _closedReason,
      }),
      headers: const {
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  /// Opens a Server-Sent Events stream with output buffering disabled.
  Response eventsResponse() {
    late final StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onCancel: () {
        _clients.remove(controller);
        if (_clients.isEmpty) {
          _keepAliveTimer?.cancel();
          _keepAliveTimer = null;
        }
        if (!controller.isClosed) {
          unawaited(controller.close());
        }
      },
    );

    if (_active) {
      _clients.add(controller);
      _ensureKeepAlive();
      controller.add(
        utf8.encode(
          'retry: 1500\nevent: open\ndata: ${jsonEncode({'active': true, 'mode': mode})}\n\n',
        ),
      );
    } else {
      final reason = _closedReason ?? 'closed';
      controller.add(
        utf8.encode(
          'event: closed\ndata: ${jsonEncode({'reason': reason, 'mode': mode})}\n\n',
        ),
      );
      unawaited(controller.close());
    }

    return Response.ok(
      controller.stream,
      headers: const {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache, no-store',
        'x-accel-buffering': 'no',
      },
      context: const {'shelf.io.buffer_output': false},
    );
  }

  /// Broadcasts a close/expiry event to all connected browsers and waits briefly
  /// for the frame to flush before the HTTP server socket is closed.
  Future<void> notifyAndClose({String reason = 'closed'}) async {
    _active = false;
    _closedReason = reason;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;

    if (_clients.isEmpty) return;

    final clients = _clients.toList(growable: false);
    _clients.clear();
    final frame = utf8.encode(
      'event: closed\ndata: ${jsonEncode({'reason': reason, 'mode': mode})}\n\n',
    );
    for (final client in clients) {
      if (!client.isClosed) {
        try {
          client.add(frame);
        } catch (_) {}
      }
    }

    // Allow dart:io HttpResponse to write the SSE frame, close the stream so
    // chunked transfer encoding emits its terminating chunk cleanly, and wait
    // briefly for the socket flush before _server?.close(force: true) runs.
    await Future<void>.delayed(const Duration(milliseconds: 40));
    for (final client in clients) {
      if (!client.isClosed) {
        try {
          await client.close();
        } catch (_) {}
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }

  void _ensureKeepAlive() {
    if (_keepAliveTimer != null) return;
    _keepAliveTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (_clients.isEmpty) {
        _keepAliveTimer?.cancel();
        _keepAliveTimer = null;
        return;
      }
      final ping = utf8.encode(': keepalive\n\n');
      for (final client in _clients.toList(growable: false)) {
        if (!client.isClosed) {
          try {
            client.add(ping);
          } catch (_) {}
        }
      }
    });
  }
}

/// Shared look and feel of the pages DropNet serves to browsers (the Web
/// Portal and the Temporary Share): brand assets, page chrome and the PIN
/// gate. Presentation only: nothing here reads or changes transfer state.
class WebPortalKit {
  WebPortalKit._();

  /// URL prefix of the static brand assets, served by both web servers.
  static const String assetBase = '/_dropnet';
  static const String officialSite = 'https://dropnet.arijeet.in';
  static const String officialSource = 'https://git-dropnet.arijeet.in';

  static const String _iconAsset = 'assets/icon/app_icon.png';
  static const int _iconSize = 512;

  static const Map<String, String> securityHeaders = {
    'x-content-type-options': 'nosniff',
    'x-frame-options': 'DENY',
    'referrer-policy': 'no-referrer',
    'content-security-policy':
        "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'",
  };

  /// Middleware attaching standard defensive headers to every served HTTP response.
  static Middleware securityHeadersMiddleware() {
    return (Handler innerHandler) {
      return (Request request) async {
        final response = await innerHandler(request);
        return response.change(headers: securityHeaders);
      };
    };
  }

  /// Extracts the client IP from a Shelf request.
  static String remoteIp(Request request) {
    final info = request.context['shelf.io.connection_info'];
    if (info is HttpConnectionInfo) {
      return info.remoteAddress.address;
    }
    return 'unknown';
  }

  /// Reads up to [maxBytes] from [request] and returns `null` if the body
  /// exceeds the cap, preventing unbounded RAM allocation on control routes.
  static Future<String?> readBoundedBodyString(
    Request request, {
    int maxBytes = 64 * 1024,
  }) async {
    final contentLength = request.contentLength;
    if (contentLength != null && contentLength > maxBytes) {
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request.read()) {
      if (builder.length + chunk.length > maxBytes) {
        return null;
      }
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  }

  static final HtmlEscape _escape = const HtmlEscape();
  static String esc(String value) => _escape.convert(value);

  // ---------------------------------------------------------------------------
  // Host facts shown on every page: app name, version (no build number) and
  // the platform the host app runs on.

  static String? _cachedVersion;
  static String? _cachedPlatformSvg;
  static String? _cachedPlatformAssetPath;
  static int _inlineSvgSeq = 0;

  /// `2.5.3` from `version: 2.5.3+27` in the bundled pubspec.yaml.
  static Future<String> versionName() async {
    await _warmPlatformSvg();
    if (_cachedVersion != null) return _cachedVersion!;
    try {
      final pubspec = await rootBundle.loadString('pubspec.yaml');
      final match = RegExp(r'^version:\s*([^+\s]+)', multiLine: true).firstMatch(pubspec);
      if (match != null) return _cachedVersion = match.group(1)!;
    } catch (_) {}
    try {
      final info = await PackageInfo.fromPlatform();
      if (info.version.trim().isNotEmpty) return _cachedVersion = info.version.trim();
    } catch (_) {}
    return '';
  }

  static Future<void> _warmPlatformSvg() async {
    final path = PlatformLogo.currentAssetPath();
    if (path == null) return;
    if (_cachedPlatformSvg != null && _cachedPlatformAssetPath == path) return;
    try {
      final raw = await rootBundle.loadString(path);
      if (raw.contains('<svg')) {
        _cachedPlatformSvg = raw;
        _cachedPlatformAssetPath = path;
      }
    } catch (_) {}
  }

  static String get platformName => DeviceEnvironment.platformDisplayName;

  /// The iOS logo is a single black shape and must be tinted per theme.
  static bool get _platformLogoIsMono => platformName == 'iOS';

  static String _v(String version) => Uri.encodeQueryComponent(version.isEmpty ? '0' : version);

  static String iconUrl(String version) => '$assetBase/icon.png?v=${_v(version)}';

  static const int _maxInlineSvgBytes = 48 * 1024;

  /// Inline vector `<svg>` of the host platform's logo with scoped element IDs
  /// (falling back to `<img src="...platform.svg">` for large SVGs or before
  /// assets are warmed).
  static String platformLogo(String version, {String className = 'dn-platform-logo'}) {
    final path = PlatformLogo.currentAssetPath();
    if (path == null) return '';
    final cached = _cachedPlatformSvg;
    if (cached != null &&
        _cachedPlatformAssetPath == path &&
        cached.length <= _maxInlineSvgBytes) {
      return _inlinePlatformSvg(
        cached,
        className: className,
        label: platformName,
      );
    }
    return '<img class="$className" src="$assetBase/platform.svg?v=${_v(version)}" alt="${esc(platformName)}" '
        'onerror="this.remove()" />';
  }

  static String _inlinePlatformSvg(
    String rawSvg, {
    required String className,
    required String label,
  }) {
    final start = rawSvg.indexOf('<svg');
    if (start < 0) {
      return '';
    }
    var svg = rawSvg.substring(start).trim();
    final scope = 'dn_pl_${++_inlineSvgSeq}_';

    // Scope internal defs IDs (masks, filters, gradients) so multiple inline
    // logos rendered on the same document never collide.
    final ids = <String>{};
    for (final m in RegExp(r'\bid="([^"]+)"').allMatches(svg)) {
      final id = m.group(1);
      if (id != null && id.isNotEmpty) ids.add(id);
    }
    for (final id in ids) {
      final escaped = RegExp.escape(id);
      svg = svg
          .replaceAll('id="$id"', 'id="$scope$id"')
          .replaceAll('href="#$id"', 'href="#$scope$id"')
          .replaceAll(RegExp('url\\(#$escaped\\)'), 'url(#$scope$id)');
    }

    final openEnd = svg.indexOf('>');
    if (openEnd < 0) return svg;
    var openTag = svg.substring(0, openEnd + 1);
    final viewBoxMatch = RegExp(r'\bviewBox="([^"]+)"').firstMatch(openTag);
    var aspectStyle = '';
    if (viewBoxMatch != null) {
      final parts = viewBoxMatch.group(1)!.trim().split(RegExp(r'[\s,]+'));
      if (parts.length == 4) {
        final w = double.tryParse(parts[2]);
        final h = double.tryParse(parts[3]);
        if (w != null && h != null && w > 0 && h > 0) {
          aspectStyle = ' style="aspect-ratio:$w/$h"';
        }
      }
    }

    // Remove static pixel width/height attrs on inline <svg> so CSS height +
    // aspect-ratio control exact vector scaling without container clipping.
    openTag = openTag
        .replaceAll(RegExp(r'\s+(?:width|height)="[^"]*"'), '')
        .replaceAll(RegExp(r'\s+class="[^"]*"'), '')
        .replaceFirst(
          '>',
          ' class="${esc(className)}" shape-rendering="geometricPrecision" '
          'role="img" aria-label="${esc(label)}" focusable="false"$aspectStyle>',
        );

    return '$openTag${svg.substring(openEnd + 1)}';
  }

  // ---------------------------------------------------------------------------
  // Static assets.

  static Future<Uint8List>? _icon;

  /// Serves `/_dropnet/<name>`. Public on purpose: these are the same files
  /// that ship inside every app build.
  static Future<Response> serveAsset(String name) async {
    const cache = 'no-cache, must-revalidate';
    try {
      switch (name) {
        case 'dropnet.css':
          return Response.ok(
            await rootBundle.loadString('assets/web/dropnet.css'),
            headers: {'content-type': 'text/css; charset=utf-8', 'cache-control': cache},
          );
        case 'dropnet.js':
          return Response.ok(
            await rootBundle.loadString('assets/web/dropnet.js'),
            headers: {'content-type': 'text/javascript; charset=utf-8', 'cache-control': cache},
          );
        case 'icon.png':
          return Response.ok(
            await (_icon ??= _loadIcon()),
            headers: {'content-type': 'image/png', 'cache-control': cache},
          );
        case 'platform.svg':
          final path = PlatformLogo.currentAssetPath();
          if (path == null) return Response.notFound('Not found');
          return Response.ok(
            await rootBundle.loadString(path),
            headers: {'content-type': 'image/svg+xml; charset=utf-8', 'cache-control': cache},
          );
      }
    } catch (_) {
      if (name == 'icon.png') _icon = null;
    }
    return Response.notFound('Not found');
  }

  /// The app icon downscaled once with high-quality filtering (the source PNG
  /// is >1 MB), falling back to the original bytes if decoding is unavailable.
  static Future<Uint8List> _loadIcon() async {
    final data = await rootBundle.load(_iconAsset);
    final original = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    ui.Codec? codec;
    ui.Image? srcImage;
    ui.Picture? picture;
    ui.Image? scaledImage;
    try {
      codec = await ui.instantiateImageCodec(original);
      final frame = await codec.getNextFrame();
      srcImage = frame.image;
      if (srcImage.width <= _iconSize && srcImage.height <= _iconSize) {
        return original;
      }
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final srcRect = ui.Rect.fromLTWH(
        0,
        0,
        srcImage.width.toDouble(),
        srcImage.height.toDouble(),
      );
      final dstRect = ui.Rect.fromLTWH(
        0,
        0,
        _iconSize.toDouble(),
        _iconSize.toDouble(),
      );
      final paint = ui.Paint()
        ..filterQuality = ui.FilterQuality.high
        ..isAntiAlias = true;
      canvas.drawImageRect(srcImage, srcRect, dstRect, paint);
      picture = recorder.endRecording();
      scaledImage = await picture.toImage(_iconSize, _iconSize);
      final png = await scaledImage.toByteData(format: ui.ImageByteFormat.png);
      if (png != null) return png.buffer.asUint8List();
    } catch (_) {
    } finally {
      scaledImage?.dispose();
      picture?.dispose();
      srcImage?.dispose();
      codec?.dispose();
    }
    return original;
  }

  // ---------------------------------------------------------------------------
  // Page chrome.

  /// Everything inside `<head>` except page specific scripts.
  static String head({required String title, required String version}) {
    final v = _v(version);
    final monoStyle = _platformLogoIsMono
        ? '<style>.dn-platform-logo{filter:var(--mono-logo-filter)}</style>'
        : '';
    return '''
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
  <meta name="color-scheme" content="light dark" />
  <meta name="description" content="DropNet: private file sharing across your local network." />
  <meta name="theme-color" content="#f3f7f4" media="(prefers-color-scheme: light)" />
  <meta name="theme-color" content="#060d0a" media="(prefers-color-scheme: dark)" />
  <title>${esc(title)}</title>
  <link rel="icon" type="image/png" href="$assetBase/icon.png?v=$v" />
  <link rel="apple-touch-icon" href="$assetBase/icon.png?v=$v" />
  <link rel="stylesheet" href="$assetBase/dropnet.css?v=$v" />
  <script>(function(){try{var t=localStorage.getItem('dropnet-theme');if(t==='light'||t==='dark'){document.documentElement.setAttribute('data-theme',t);}}catch(e){}})();</script>
  $monoStyle''';
  }

  /// Animated background layer, placed first in `<body>`.
  static const String backdrop =
      '<div class="dn-backdrop" aria-hidden="true"><span></span><span></span></div>';

  static String header({required String version, required String section}) {
    final v = _v(version);
    final versionChip = version.isEmpty ? '' : '<span class="dn-host-version">v${esc(version)}</span>';
    return '''
<header class="dn-nav">
  <div class="dn-nav-inner">
    <a class="dn-brand" href="$officialSite" target="_blank" rel="noopener noreferrer" aria-label="DropNet website (opens in a new tab)">
      <img class="dn-brand-logo" src="$assetBase/icon.png?v=$v" alt="" width="36" height="36" />
      <span class="dn-brand-text"><span class="dn-brand-name">DropNet</span><span class="dn-brand-section">${esc(section)}</span></span>
    </a>
    <div class="dn-nav-actions">
      <span class="dn-host-chip" title="Hosted by DropNet for ${esc(platformName)}">
        ${platformLogo(version)}<span class="dn-host-name">DropNet for ${esc(platformName)}</span>$versionChip
      </span>
      <button class="dn-icon-btn dn-theme-toggle" type="button" data-theme-toggle aria-label="Switch between light and dark theme" title="Switch theme">$_sunSvg$_moonSvg</button>
    </div>
  </div>
</header>''';
  }

  /// Footer plus the shared script. Place right before the page's own script.
  static String footer({required String version}) {
    final v = _v(version);
    final versionText = version.isEmpty ? '' : ' <span class="dn-dot-sep">·</span> v${esc(version)}';
    return '''
<footer class="dn-footer">
  <div class="dn-footer-inner">
    <div class="dn-footer-brand">
      <img class="dn-footer-logo" src="$assetBase/icon.png?v=$v" alt="" width="40" height="40" loading="lazy" />
      <div class="dn-footer-copy">
        <strong>DropNet</strong>
        <span class="dn-footer-host">${platformLogo(version)}DropNet for ${esc(platformName)}$versionText</span>
      </div>
    </div>
    <nav class="dn-footer-links" aria-label="Official DropNet pages">
      <a href="$officialSite" target="_blank" rel="noopener noreferrer">$_downloadSvg<span>Get DropNet</span></a>
      <a href="$officialSource" target="_blank" rel="noopener noreferrer">$_githubSvg<span>Source code</span></a>
    </nav>
  </div>
</footer>
<div class="dn-toasts" id="dnToasts" role="status" aria-live="polite"></div>
<script src="$assetBase/dropnet.js?v=$v"></script>''';
  }

  /// The DropNet icon with radar rings rippling out of it.
  static String orb(String version, {String size = 'md', String badge = ''}) {
    final badgeHtml = badge.isEmpty ? '' : '<span class="dn-orb-badge">$badge</span>';
    return '<div class="dn-orb dn-orb--$size" aria-hidden="true">'
        '<span class="dn-orb-ring"></span><span class="dn-orb-ring"></span><span class="dn-orb-ring"></span>'
        '<img class="dn-orb-logo" src="$assetBase/icon.png?v=${_v(version)}" alt="" />$badgeHtml</div>';
  }

  /// PIN gate shared by both servers. The form contract (POST [action] with a
  /// `pin` field) is unchanged.
  static String renderPinGate({
    required String version,
    required String section,
    required String action,
    required String message,
    bool error = false,
  }) {
    final errorHtml = error
        ? '<p class="dn-alert dn-alert--error" role="alert">$_alertSvg<span>Incorrect PIN. Please try again.</span></p>'
        : '';
    return '''
<!DOCTYPE html>
<html lang="en">
<head>
${head(title: 'DropNet · PIN required', version: version)}
</head>
<body class="dn-page">
  $backdrop
  ${header(version: version, section: section)}
  <main class="dn-main dn-gate">
    <section class="dn-card dn-gate-card dn-rise${error ? ' dn-shake' : ''}">
      ${orb(version, size: 'sm', badge: _lockSvg)}
      <p class="dn-eyebrow">Protected</p>
      <h1 class="dn-title">PIN required</h1>
      <p class="dn-lead">${esc(message)}</p>
      <form method="POST" action="$action" class="dn-gate-form">
        <label class="dn-label" for="pin">PIN</label>
        <div class="dn-pin-field">
          <input class="dn-input dn-input--pin" type="password" id="pin" name="pin" autocomplete="one-time-code" autocapitalize="off" autocorrect="off" spellcheck="false" autofocus required />
          <button type="button" class="dn-pin-reveal" data-pin-reveal aria-label="Show PIN" title="Show PIN">$_eyeSvg</button>
        </div>
        $errorHtml
        <button type="submit" class="dn-btn dn-btn--primary dn-btn--block dn-btn--lg">Unlock$_arrowSvg</button>
      </form>
      <p class="dn-fine">Ask the person sharing for the PIN shown in their DropNet app.</p>
    </section>
  </main>
  ${footer(version: version)}
</body>
</html>
''';
  }

  // ---------------------------------------------------------------------------
  // File downloads.

  /// `Content-Disposition` value for downloading [fileName].
  ///
  /// dart:io rejects any header value outside printable ASCII, so a raw
  /// non-ASCII name (e.g. the U+202F before "AM"/"PM" in macOS screenshot
  /// names, accents, emoji) would fail the whole response. The name goes out
  /// as an ASCII fallback plus the RFC 6266 / RFC 5987 UTF-8 form.
  static String contentDisposition(String fileName) {
    final fallback = StringBuffer();
    for (final rune in fileName.runes) {
      final isSafe = rune >= 0x20 && rune < 0x7F && rune != 0x22 && rune != 0x5C;
      fallback.write(isSafe ? String.fromCharCode(rune) : '_');
    }
    final encoded = Uri.encodeComponent(fileName)
        .replaceAll("'", '%27')
        .replaceAll('(', '%28')
        .replaceAll(')', '%29')
        .replaceAll('*', '%2A');
    return 'attachment; filename="$fallback"; filename*=UTF-8\'\'$encoded';
  }

  // ---------------------------------------------------------------------------
  // File presentation (kept in sync with `fileKind` in assets/web/index.html).

  static String fileKind(String name) {
    final ext = p.extension(name).toLowerCase();
    if ({'.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.svg', '.heic', '.heif'}.contains(ext)) return 'image';
    if ({'.mp4', '.mov', '.mkv', '.avi', '.webm', '.m4v', '.3gp'}.contains(ext)) return 'video';
    if ({'.mp3', '.wav', '.flac', '.aac', '.ogg', '.m4a', '.opus'}.contains(ext)) return 'audio';
    if (ext == '.pdf') return 'pdf';
    if ({'.doc', '.docx', '.odt', '.rtf'}.contains(ext)) return 'doc';
    if ({'.xls', '.xlsx', '.csv', '.ods'}.contains(ext)) return 'sheet';
    if ({'.ppt', '.pptx', '.odp'}.contains(ext)) return 'slides';
    if ({'.txt', '.md', '.json', '.xml', '.yaml', '.yml', '.ini', '.log'}.contains(ext)) return 'text';
    if ({'.dart', '.js', '.ts', '.tsx', '.jsx', '.py', '.java', '.kt', '.cpp', '.c', '.h', '.hpp', '.cs', '.php', '.go', '.rs', '.swift', '.html', '.css', '.scss', '.sql', '.sh', '.bat', '.ps1'}.contains(ext)) return 'code';
    if ({'.zip', '.rar', '.7z', '.tar', '.gz'}.contains(ext)) return 'archive';
    if ({'.apk', '.aab', '.apks', '.xapk', '.exe', '.msi', '.msix', '.dmg', '.pkg', '.deb', '.rpm', '.appimage', '.ipa'}.contains(ext)) return 'app';
    return 'file';
  }

  static String fileIcon(String kind) {
    final body = switch (kind) {
      'image' => '<rect x="3" y="3" width="18" height="18" rx="4"/><circle cx="9" cy="9" r="2"/><path d="m21 15-3.1-3.1a2 2 0 0 0-2.8 0L6 21"/>',
      'video' => '<rect x="2.5" y="6" width="13" height="12" rx="3"/><path d="m15.5 10.5 6-3.5v10l-6-3.5"/>',
      'audio' => '<path d="M9 18V5l12-2v13"/><circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/>',
      'pdf' || 'doc' || 'text' => '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5M9 13h6M9 17h4"/>',
      'sheet' => '<rect x="3" y="3" width="18" height="18" rx="3"/><path d="M3 9h18M3 15h18M9 3v18"/>',
      'slides' => '<rect x="3" y="4" width="18" height="12" rx="2.5"/><path d="M12 16v4M8 20h8"/>',
      'code' => '<path d="m8 8-4 4 4 4M16 8l4 4-4 4M13.5 5l-3 14"/>',
      'archive' => '<rect x="3" y="4" width="18" height="5" rx="1.5"/><path d="M5 9v9a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V9M10 13h4"/>',
      'app' => '<rect x="6" y="2.5" width="12" height="19" rx="3"/><path d="M11 18h2"/>',
      _ => '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/>',
    };
    return '<svg viewBox="0 0 24 24" aria-hidden="true">$body</svg>';
  }

  // ---------------------------------------------------------------------------
  // Icons.

  static const String downloadSvg =
      '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 4v11m0 0-4.5-4.5M12 15l4.5-4.5M5 20h14"/></svg>';
  static const String checkSvg =
      '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="m5 12.5 4.5 4.5L19 7.5"/></svg>';
  static const String shieldSvg =
      '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 3 5 6v5c0 4.4 3 8.3 7 9.5 4-1.2 7-5.1 7-9.5V6z"/><path d="m9 12 2 2 4-4"/></svg>';
  static const String _downloadSvg = downloadSvg;
  static const String _lockSvg =
      '<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="5" y="10.5" width="14" height="10" rx="2.5"/><path d="M8 10.5V8a4 4 0 0 1 8 0v2.5"/></svg>';
  static const String _eyeSvg =
      '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12z"/><circle cx="12" cy="12" r="3"/></svg>';
  static const String _arrowSvg =
      '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12h14m-5-5 5 5-5 5"/></svg>';
  static const String _alertSvg =
      '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 7.5v5.5M12 16.5v.01"/></svg>';
  static const String _sunSvg =
      '<svg class="dn-sun" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2.5v2M12 19.5v2M4.6 4.6l1.4 1.4M18 18l1.4 1.4M2.5 12h2M19.5 12h2M4.6 19.4 6 18M18 6l1.4-1.4"/></svg>';
  static const String _moonSvg =
      '<svg class="dn-moon" viewBox="0 0 24 24" aria-hidden="true"><path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z"/></svg>';
  static const String _githubSvg =
      '<svg class="dn-fill" viewBox="0 0 24 24" aria-hidden="true"><path d="M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12"/></svg>';
}
