import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:samba_air/models/connection_config.dart';
import 'package:samba_air/services/remote_whip.dart';

// Link remoto v2 (PLAN-SAMBA-CONEXION-DIRECTA.md). Expected pins computed with OpenSSL:
//   openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64url
void main() {
  group('spkiSha256 = OpenSSL', () {
    test('EC P-256', () {
      final der = File('test/fixtures/ec_p256.der').readAsBytesSync();
      expect(spkiSha256(der), 'Efv78xvG1Fc1nvzHirC9Waeq7A6uDtvMJR4mmIKdOxs');
    });
    test('RSA 2048', () {
      final der = File('test/fixtures/rsa2048.der').readAsBytesSync();
      expect(spkiSha256(der), 'aBLV2_PVzq5bZ731xamo-rfB4y7fBlE9MY-f_J5x-uY');
    });
    test('basura → null, no excepción', () {
      expect(spkiSha256(Uint8List.fromList([0x30, 0x82, 0xFF])), isNull);
    });
  });

  test('normalizePin acepta prefijo, padding y base64 estándar', () {
    expect(normalizePin('sha256/Efv78xvG1Fc1nvzHirC9Waeq7A6uDtvMJR4mmIKdOxs='),
        'Efv78xvG1Fc1nvzHirC9Waeq7A6uDtvMJR4mmIKdOxs');
    expect(normalizePin('aBLV2/PVzq5bZ731xamo+rfB4y7fBlE9MY+f/J5x+uY='),
        'aBLV2_PVzq5bZ731xamo-rfB4y7fBlE9MY-f_J5x-uY');
  });

  final v2 = {
    'app': 'samba-air', 'v': 2, 'host': 'SAMBA Web',
    'whip': {
      'urls': ['https://179.24.66.109:8443/whip/', 'https://[2800:a4::1]:8443/whip/', 'http://inseguro/whip/'],
      'token': 'tok_abc', 'fp': 'sha256/Efv78xvG1Fc1nvzHirC9Waeq7A6uDtvMJR4mmIKdOxs',
      'exp': 4102444800, 'role': 'cam',
    },
  };

  test('QR v2 → remoto; descarta URLs no https', () {
    final c = ConnectionConfig.tryParse(jsonEncode(v2))!;
    expect(c.whip!.isRemote, isTrue);
    expect(c.whip!.urls, hasLength(2));
    expect(c.whip!.token, 'tok_abc');
    expect(c.whip!.expired, isFalse);
    expect(c.preferredTransport, Transport.whip);
  });

  test('link sambaair://j/<base64url sin padding> = mismo contenido', () {
    final b = base64Url.encode(utf8.encode(jsonEncode(v2))).replaceAll('=', '');
    final c = ConnectionConfig.tryParse('sambaair://j/$b')!;
    expect(c.whip!.isRemote, isTrue);
    expect(c.host, 'SAMBA Web');
  });

  test('QR v1 sigue igual (LAN, no remoto)', () {
    final c = ConnectionConfig.tryParse(jsonEncode({
      'app': 'vortexcam', 'whip': {'url': 'http://192.168.1.14:8080/whip/'},
    }))!;
    expect(c.whip!.url, 'http://192.168.1.14:8080/whip/');
    expect(c.whip!.isRemote, isFalse);
  });

  test('sin huella o sin token NO es remoto', () {
    final m = jsonDecode(jsonEncode(v2)) as Map<String, dynamic>;
    (m['whip'] as Map).remove('fp');
    expect(ConnectionConfig.tryParse(jsonEncode(m))!.whip!.isRemote, isFalse);
  });

  test('link vencido', () {
    final m = jsonDecode(jsonEncode(v2)) as Map<String, dynamic>;
    (m['whip'] as Map)['exp'] = 1000;
    expect(ConnectionConfig.tryParse(jsonEncode(m))!.whip!.expired, isTrue);
  });

  group('HTTPS real con huella anclada (servidor local con el certificado de prueba)', () {
    late HttpServer srv;
    late String base4, base6;
    String? gotAuth;
    setUpAll(() async {
      final ctx = SecurityContext()
        ..useCertificateChain('test/fixtures/ec_p256.pem')
        ..usePrivateKey('test/fixtures/ec_p256.key.pem');
      srv = await HttpServer.bindSecure(InternetAddress.anyIPv6, 0, ctx, v6Only: false);
      srv.listen((r) async {
        gotAuth = r.headers.value('authorization');
        r.response.statusCode = r.method == 'GET' ? 404 : 201;
        await r.response.close();
      });
      base4 = 'https://127.0.0.1:${srv.port}/whip/';
      base6 = 'https://[::1]:${srv.port}/whip/';
    });
    tearDownAll(() => srv.close(force: true));

    test('huella correcta → elige IPv6 primero y el POST lleva Bearer', () async {
      final pc = PinnedClient('sha256/Efv78xvG1Fc1nvzHirC9Waeq7A6uDtvMJR4mmIKdOxs');
      final pick = await pickRemote([base4, base6], pc);
      expect(pick.base.host, '::1');
      final r = await pc.client.post(pick.base.resolve('cam1'), headers: {'Authorization': 'Bearer t0k'});
      expect(r.statusCode, 201);
      expect(gotAuth, 'Bearer t0k');
      pc.close();
    });

    test('huella falsa → rechaza y explica', () async {
      final pc = PinnedClient('sha256/aBLV2_PVzq5bZ731xamo-rfB4y7fBlE9MY-f_J5x-uY');
      await expectLater(pickRemote([base4, base6], pc),
          throwsA(predicate((e) => e.toString().contains('huella no coincide'))));
      expect(pc.pinMismatch, isTrue);
      pc.close();
    });

    test('nadie escucha → error legible, no cuelga', () async {
      final pc = PinnedClient('sha256/Efv78xvG1Fc1nvzHirC9Waeq7A6uDtvMJR4mmIKdOxs');
      await expectLater(pickRemote(['https://127.0.0.1:1/whip/'], pc,
          perTry: const Duration(seconds: 3)), throwsA(isA<Exception>()));
      pc.close();
    });
  });

  test('link roto → null', () {
    expect(ConnectionConfig.tryParse('sambaair://j/%%%no-base64'), isNull);
  });
}
