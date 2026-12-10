import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';

const _version = '0.1.0';
const _maxSpans = 300;
const _flushAt = 50;
const _flushEvery = Duration(seconds: 5);
const _maxStored = 20;

final _rng = Random.secure();

String _hex(int bytes) {
  String s;
  do {
    s = List.generate(bytes, (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  } while (RegExp(r'^0+$').hasMatch(s));
  return s;
}

int _ms() => DateTime.now().millisecondsSinceEpoch;

/// A span; [end] records it.
class KetSpan {
  KetSpan._(this.traceId, this.parentId, this.name, this.kind, this.start, this.part, Map<String, Object?> attrs)
      : spanId = _hex(8) {
    this.attrs.addAll(attrs);
  }

  final String traceId;
  final String spanId;
  final String? parentId;
  final String name;
  final int kind;
  final int start;
  final String? part;
  final attrs = <String, Object?>{};
  final events = <Map<String, Object?>>[];
  int? _end;
  bool error = false;

  void setAttribute(String key, Object? value) => attrs[key] = value;

  void addEvent(String name, [Map<String, Object?> attrs = const {}]) =>
      events.add({'name': name, 'time': _ms(), 'attrs': attrs});

  String traceparent() => '00-$traceId-$spanId-01';

  void end([int? at]) {
    if (_end != null) return;
    _end = at ?? _ms();
    KetTracing._record(this);
  }

  /// Ends an HTTP client span with the response status (0: no response).
  void endHttp(int status) {
    attrs['http.response.status_code'] = status;
    if (status == 0 || status >= 500) error = true;
    end();
  }
}

/// Zero-config tracing (21 §6.3): settings from `GET /f/v1/bootstrap` with the publishable key, spans to the OTLP
/// receiver as OTLP/HTTP JSON (`ket.source=sdk:flutter`), a disk queue for batches Ket could not take.
class KetTracing {
  KetTracing._();

  static String? _key;
  static String _host = '';
  static String _session = '';
  static String? _service;
  static String? _version_;
  static String? _environment;
  static bool Function()? _consent;
  static Map<String, dynamic>? _settings;
  static bool _on = false;
  static bool _sampled = true;
  static List<RegExp> _origins = [];
  static List<KetSpan> _buf = [];
  static Timer? _timer;
  static int _attempt = 0;
  static File? _queue;
  static HttpClient Function() _client = HttpClient.new;
  static HttpOverrides? _prevOverrides;
  static KetSpan? _appStart;

  /// The span new spans are children of (set by [withSpan]).
  static KetSpan? active;

  /// Starts tracing. [appStartTime] (ms) defaults to now; the `app_start.cold` span ends at the first frame.
  static Future<void> init({
    required String key,
    required String host,
    String? sessionId,
    String? service,
    String? appVersion,
    String? environment,
    bool Function()? consent,
    bool tracing = true,
    int? appStartTime,
    Directory? queueDir,
    Map<String, dynamic>? boot,
    HttpClient Function()? httpClient,
  }) async {
    if (_key != null || !tracing) return;
    _key = key;
    _host = host.replaceAll(RegExp(r'/+$'), '');
    _session = sessionId ?? _hex(16);
    _service = service;
    _version_ = appVersion;
    _environment = environment;
    _consent = consent;
    _on = true;
    if (httpClient != null) _client = httpClient;
    _origins = [_originRe(_origin(_host))];
    _queue = File('${(queueDir ?? Directory.systemTemp).path}/ket_traces_${key.hashCode.toRadixString(16)}.json');
    _appStart = startSpan('app_start.cold', attrs: {'app_start.type': 'cold'}, parent: null, start: appStartTime, part: 'app_start');
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _appStart?.end();
      _appStart = null;
    });
    _prevOverrides = HttpOverrides.current;
    HttpOverrides.global = _KetHttpOverrides(_prevOverrides);

    final t = boot ?? await _bootstrap();
    if (t == null || t['enabled'] != true) {
      shutdown();
      return;
    }
    _settings = t;
    final sample = (t['sample'] as num?)?.toDouble() ?? 1.0;
    final tail = _session.replaceAll('-', '');
    _sampled = int.parse(tail.substring(tail.length - 8), radix: 16) / 4294967296 < sample;
    _origins = [
      _origin(_host),
      ...((t['propagate_origins'] as List?) ?? const []).cast<String>().where((o) => o != 'self'),
    ].map(_originRe).toList();
    await _sendStored();
    await flush();
  }

  /// Removes the instrumentation and drops what was recorded.
  static void shutdown() {
    if (HttpOverrides.current is _KetHttpOverrides) HttpOverrides.global = _prevOverrides;
    _timer?.cancel();
    _timer = null;
    _buf = [];
    _key = null;
    _settings = null;
    _on = false;
    active = null;
    _appStart = null;
    _client = HttpClient.new;
  }

  static bool get isRecording => _on && _sampled && (_consent?.call() ?? true);

  static bool _part(String? p) => p == null || (_settings?['mobile'] as Map?)?[p] != false;

  static KetSpan startSpan(String name, {Map<String, Object?> attrs = const {}, KetSpan? parent, bool root = false, int kind = 1, int? start, String? part}) {
    final p = root ? null : (parent ?? active);
    return KetSpan._(p?.traceId ?? _hex(16), p?.spanId, name, kind, start ?? _ms(), part, attrs);
  }

  /// Runs [fn] with a new span active; it ends when the future settles.
  static Future<T> withSpan<T>(String name, Future<T> Function(KetSpan s) fn, {Map<String, Object?> attrs = const {}}) async {
    final s = startSpan(name, attrs: attrs);
    final prev = active;
    active = s;
    try {
      return await fn(s);
    } catch (_) {
      s.error = true;
      rethrow;
    } finally {
      active = prev;
      s.end();
    }
  }

  /// A client span for a request to [url], or null when it is not traced (off, Ket's own endpoints, `http` off).
  static KetSpan? clientSpan(String method, String url) {
    if (_key == null || _own(url) || !_part('http') || (_settings != null && !isRecording)) return null;
    return startSpan('HTTP ${method.toUpperCase()}',
        attrs: {'http.request.method': method.toUpperCase(), 'url.full': url.split('?').first}, kind: 3, part: 'http');
  }

  /// `traceparent` for Ket's host and the env's `propagate_origins` only.
  static Map<String, String> headersFor(String url, KetSpan s) {
    final o = _origin(url);
    return o.isNotEmpty && _origins.any((r) => r.hasMatch(o)) ? {'traceparent': s.traceparent()} : const {};
  }

  static bool _own(String url) =>
      url.startsWith(_host) && RegExp(r'/(i/v1/|otlp/v1/|f/v1/bootstrap)').hasMatch(url);

  static void _record(KetSpan s) {
    if (_key == null || (_settings != null && !isRecording) || (_consent != null && !_consent!())) return;
    if (_buf.length >= _maxSpans) _buf.removeAt(0);
    _buf.add(s);
    if (_buf.length >= _flushAt) {
      unawaited(flush());
    } else {
      _timer ??= Timer(_flushEvery, () => unawaited(flush()));
    }
  }

  /// Sends the recorded spans now (once the env's settings are in).
  static Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    if (_settings == null || !_on) return;
    final spans = _buf.where((s) => _part(s.part)).toList();
    _buf = [];
    if (spans.isEmpty || !_sampled) return;
    final b = _body(spans);
    if (!await _send(b)) await _store(b);
  }

  static Future<Map<String, dynamic>?> _bootstrap() async {
    try {
      final c = _client();
      final req = await c.getUrl(Uri.parse('$_host/f/v1/bootstrap'));
      req.headers.set('authorization', 'Bearer $_key');
      final res = await req.close();
      final text = await res.transform(utf8.decoder).join();
      c.close();
      if (res.statusCode != 200) return null;
      return (jsonDecode(text) as Map<String, dynamic>)['tracing'] as Map<String, dynamic>?;
    } catch (_) {
      return null;
    }
  }

  /// true when the batch is done with; false when it should wait and retry (02 §4.13).
  static Future<bool> _send(String body) async {
    var status = 0;
    try {
      final c = _client();
      final req = await c.postUrl(Uri.parse('$_host/otlp/v1/traces?k=${Uri.encodeQueryComponent(_key ?? '')}'));
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(body));
      final res = await req.close();
      await res.drain<void>();
      c.close();
      status = res.statusCode;
    } catch (_) {
      status = 0;
    }
    if ((status >= 200 && status < 300) || (status >= 400 && status < 500 && status != 408 && status != 429)) {
      _attempt = 0;
      return true;
    }
    final delay = min(300000, 1000 << min(_attempt++, 8));
    Timer(Duration(milliseconds: (delay * (0.5 + _rng.nextDouble() / 2)).round()), () => unawaited(_sendStored()));
    return false;
  }

  static Future<List<String>> _stored() async {
    try {
      final f = _queue;
      if (f == null || !await f.exists()) return [];
      return (jsonDecode(await f.readAsString()) as List).cast<String>();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _store(String b) async {
    final l = [...await _stored(), b];
    final keep = l.length > _maxStored ? l.sublist(l.length - _maxStored) : l;
    await _queue?.writeAsString(jsonEncode(keep));
  }

  static Future<void> _sendStored() async {
    final l = await _stored();
    if (l.isEmpty) return;
    if (await _queue!.exists()) await _queue!.delete();
    for (var n = 0; n < l.length; n++) {
      if (!await _send(l[n])) {
        for (final rest in l.sublist(n)) {
          await _store(rest);
        }
        return;
      }
    }
  }

  static List<Map<String, Object?>> _kv(Map<String, Object?> m) => [
        for (final e in m.entries)
          if (e.value != null)
            {
              'key': e.key,
              'value': switch (e.value) {
                bool v => {'boolValue': v},
                int v => {'intValue': '$v'},
                double v => {'doubleValue': v},
                Object v => {'stringValue': '$v'},
                null => {'stringValue': ''},
              },
            },
      ];

  static String _body(List<KetSpan> spans) => jsonEncode({
        'resourceSpans': [
          {
            'resource': {
              'attributes': _kv({
                'service.name': _service ?? _settings?['service'] ?? 'flutter-app',
                'service.version': _version_,
                'deployment.environment.name': _environment,
                'telemetry.sdk.name': 'ket_tracing',
                'telemetry.sdk.language': 'dart',
                'telemetry.sdk.version': _version,
                'ket.source': 'sdk:flutter',
                'session.id': _session,
                'os.name': Platform.operatingSystem,
              }),
            },
            'scopeSpans': [
              {
                'scope': {'name': 'ket_tracing', 'version': _version},
                'spans': [
                  for (final s in spans)
                    {
                      'traceId': s.traceId,
                      'spanId': s.spanId,
                      if (s.parentId != null) 'parentSpanId': s.parentId,
                      'name': s.name,
                      'kind': s.kind,
                      'startTimeUnixNano': '${s.start}000000',
                      'endTimeUnixNano': '${s._end ?? s.start}000000',
                      'attributes': _kv(s.attrs),
                      'events': [
                        for (final e in s.events)
                          {'name': e['name'], 'timeUnixNano': '${e['time']}000000', 'attributes': _kv(e['attrs'] as Map<String, Object?>)},
                      ],
                      if (s.error) 'status': {'code': 2},
                    },
                ],
              },
            ],
          },
        ],
      });
}

String _origin(String url) {
  try {
    final u = Uri.parse(url);
    if (!u.hasScheme || u.host.isEmpty) return '';
    return '${u.scheme}://${u.host}${u.hasPort ? ':${u.port}' : ''}'.toLowerCase();
  } catch (_) {
    return '';
  }
}

// `https://*.example.com` matches any subdomain (21 §6.1)
RegExp _originRe(String o) => RegExp(
    '^${o.replaceAll(RegExp(r'/+$'), '').toLowerCase().split('*.').map(RegExp.escape).join(r'(?:[a-z0-9-]+\.)+')}\$');

/// `MaterialApp(navigatorObservers: [KetNavigatorObserver()])`: a `navigation` span per route change, ending at the
/// next frame (the route built).
class KetNavigatorObserver extends NavigatorObserver {
  void _nav(Route<dynamic>? to, Route<dynamic>? from, String action) {
    if (!KetTracing._part('screens') || KetTracing._key == null) return;
    final s = KetTracing.startSpan('navigation', root: true, part: 'screens', attrs: {
      'screen.name': to?.settings.name ?? to?.runtimeType.toString(),
      'screen.previous': from?.settings.name,
      'navigation.action': action,
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => s.end());
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _nav(route, previousRoute, 'push');

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _nav(previousRoute, route, 'pop');

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) => _nav(newRoute, oldRoute, 'replace');
}

/// `dart:io` HTTP (21 §6.3): every HttpClient the app creates opens its requests through Ket's client spans.
class _KetHttpOverrides extends HttpOverrides {
  _KetHttpOverrides(this._prev);

  final HttpOverrides? _prev;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _KetHttpClient(_prev?.createHttpClient(context) ?? super.createHttpClient(context));
}

class _KetHttpClient implements HttpClient {
  _KetHttpClient(this._c);

  final HttpClient _c;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final s = KetTracing.clientSpan(method, url.toString());
    final HttpClientRequest req;
    try {
      req = await _c.openUrl(method, url);
    } catch (_) {
      s?.endHttp(0);
      rethrow;
    }
    if (s != null) {
      KetTracing.headersFor(url.toString(), s).forEach(req.headers.set);
      unawaited(req.done.then((r) => s.endHttp(r.statusCode), onError: (_) => s.endHttp(0)));
    }
    return req;
  }

  @override
  Future<HttpClientRequest> open(String method, String host, int port, String path) =>
      openUrl(method, Uri(scheme: 'http', host: host, port: port).resolve(path));
  @override
  Future<HttpClientRequest> get(String host, int port, String path) => open('GET', host, port, path);
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);
  @override
  Future<HttpClientRequest> post(String host, int port, String path) => open('POST', host, port, path);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);
  @override
  Future<HttpClientRequest> put(String host, int port, String path) => open('PUT', host, port, path);
  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);
  @override
  Future<HttpClientRequest> delete(String host, int port, String path) => open('DELETE', host, port, path);
  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('DELETE', url);
  @override
  Future<HttpClientRequest> head(String host, int port, String path) => open('HEAD', host, port, path);
  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('HEAD', url);
  @override
  Future<HttpClientRequest> patch(String host, int port, String path) => open('PATCH', host, port, path);
  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('PATCH', url);

  @override
  bool get autoUncompress => _c.autoUncompress;
  @override
  set autoUncompress(bool v) => _c.autoUncompress = v;
  @override
  Duration? get connectionTimeout => _c.connectionTimeout;
  @override
  set connectionTimeout(Duration? v) => _c.connectionTimeout = v;
  @override
  Duration get idleTimeout => _c.idleTimeout;
  @override
  set idleTimeout(Duration v) => _c.idleTimeout = v;
  @override
  int? get maxConnectionsPerHost => _c.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? v) => _c.maxConnectionsPerHost = v;
  @override
  String? get userAgent => _c.userAgent;
  @override
  set userAgent(String? v) => _c.userAgent = v;
  @override
  set authenticate(Future<bool> Function(Uri url, String scheme, String? realm)? f) => _c.authenticate = f;
  @override
  set authenticateProxy(Future<bool> Function(String host, int port, String scheme, String? realm)? f) =>
      _c.authenticateProxy = f;
  @override
  set badCertificateCallback(bool Function(X509Certificate cert, String host, int port)? cb) =>
      _c.badCertificateCallback = cb;
  @override
  set connectionFactory(Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)? f) =>
      _c.connectionFactory = f;
  @override
  set findProxy(String Function(Uri url)? f) => _c.findProxy = f;
  @override
  set keyLog(Function(String line)? cb) => _c.keyLog = cb;
  @override
  void addCredentials(Uri url, String realm, HttpClientCredentials credentials) =>
      _c.addCredentials(url, realm, credentials);
  @override
  void addProxyCredentials(String host, int port, String realm, HttpClientCredentials credentials) =>
      _c.addProxyCredentials(host, port, realm, credentials);
  @override
  void close({bool force = false}) => _c.close(force: force);
}
