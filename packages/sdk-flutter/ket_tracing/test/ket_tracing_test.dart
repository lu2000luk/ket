// ket_tracing against a mock Ket (bootstrap + OTLP receiver) and a third-party origin (21 §6.3). `flutter test`.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ket_tracing/ket_tracing.dart';

class Got {
  Got(this.path, this.headers, this.body);
  final String path;
  final HttpHeaders headers;
  final String body;
}

void main() {
  late HttpServer ket;
  late HttpServer other;
  final got = <Got>[];
  var tracing = <String, dynamic>{'enabled': true, 'sample': 1, 'service': 'shop-flutter', 'propagate_origins': <String>[]};
  var otlpStatus = 200;

  Future<HttpServer> serve(String tag) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    s.listen((r) async {
      final body = await utf8.decoder.bind(r).join();
      got.add(Got('$tag${r.uri}', r.headers, body));
      if (r.uri.path == '/f/v1/bootstrap') {
        r.response.write(jsonEncode({'tracing': tracing}));
      } else if (r.uri.path == '/otlp/v1/traces') {
        r.response.statusCode = otlpStatus;
      }
      await r.response.close();
    });
    return s;
  }

  String host(HttpServer s) => 'http://127.0.0.1:${s.port}';

  List<Map<String, dynamic>> spans() => [
        for (final g in got.where((g) => g.path.startsWith('/otlp/v1/traces')))
          ...((jsonDecode(g.body)['resourceSpans'][0]['scopeSpans'][0]['spans'] as List).cast<Map<String, dynamic>>()),
      ];

  Object? attr(Map<String, dynamic> s, String k) =>
      ((s['attributes'] as List).firstWhere((a) => a['key'] == k, orElse: () => {'value': {'x': null}})['value'] as Map).values.first;

  setUp(() async {
    HttpOverrides.global = null; // the test binding's mock client answers 400 to everything
    got.clear();
    otlpStatus = 200;
    tracing = {'enabled': true, 'sample': 1, 'service': 'shop-flutter', 'propagate_origins': <String>[]};
    ket = await serve('');
    other = await serve('other:');
  });

  tearDown(() async {
    KetTracing.shutdown();
    await ket.close(force: true);
    await other.close(force: true);
  });

  testWidgets('dart:io spans with traceparent only for allowed origins, navigation spans, the resource', (tester) async {
    await tester.runAsync(() async {
      await KetTracing.init(key: 'ket_pk_1', host: host(ket), sessionId: '0190a00000007000800000000000abcd', appVersion: '2.0.0');
      final c = HttpClient();
      for (final u in ['${host(ket)}/api/cart?token=x', '${host(other)}/x']) {
        final req = await c.getUrl(Uri.parse(u));
        await (await req.close()).drain<void>();
      }
      c.close();
    });
    await tester.pumpWidget(MaterialApp(navigatorObservers: [KetNavigatorObserver()], home: const Text('home')));
    await tester.pump();
    await tester.runAsync(KetTracing.flush);

    final cart = got.firstWhere((g) => g.path == '/api/cart?token=x');
    expect(cart.headers.value('traceparent'), matches(RegExp(r'^00-[0-9a-f]{32}-[0-9a-f]{16}-01$')));
    expect(got.firstWhere((g) => g.path == 'other:/x').headers.value('traceparent'), isNull);
    final s = spans();
    final gets = s.where((x) => x['name'] == 'HTTP GET').toList();
    expect(gets, hasLength(2));
    expect(gets.map((x) => attr(x, 'http.response.status_code')), everyElement('200'));
    expect(cart.headers.value('traceparent')!.split('-')[2], isIn(gets.map((x) => x['spanId'])));
    expect(s.any((x) => x['name'] == 'navigation'), isTrue);
    expect(s.any((x) => x['name'] == 'app_start.cold'), isTrue);
    final res = jsonEncode(jsonDecode(got.firstWhere((g) => g.path.startsWith('/otlp/')).body)['resourceSpans'][0]['resource']);
    for (final x in ['sdk:flutter', 'shop-flutter', '2.0.0']) {
      expect(res, contains(x));
    }
    expect(got.firstWhere((g) => g.path.startsWith('/otlp/')).path, endsWith('?k=ket_pk_1'));
  });

  testWidgets('off in the env or without consent: nothing sent', (tester) async {
    await tester.runAsync(() async {
      tracing = {'enabled': false};
      await KetTracing.init(key: 'k', host: host(ket));
      expect(HttpOverrides.current, isNull);
      KetTracing.shutdown();
      tracing = {'enabled': true, 'sample': 1};
      await KetTracing.init(key: 'k', host: host(ket), consent: () => false);
      KetTracing.startSpan('x').end();
      await KetTracing.flush();
    });
    expect(spans(), isEmpty);
  });

  testWidgets('a batch Ket could not take waits on disk and goes first on the next start', (tester) async {
    final dir = Directory.systemTemp.createTempSync('ket_tracing_test');
    await tester.runAsync(() async {
      otlpStatus = 503;
      await KetTracing.init(key: 'k', host: host(ket), queueDir: dir);
      KetTracing.startSpan('offline').end();
      await KetTracing.flush();
      KetTracing.shutdown();
      otlpStatus = 200;
      got.clear();
      await KetTracing.init(key: 'k', host: host(ket), queueDir: dir);
    });
    expect(spans().map((s) => s['name']), contains('offline'));
    dir.deleteSync(recursive: true);
  });
}
