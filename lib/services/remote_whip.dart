import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

// =============================================================================
// Remote WHIP (link v2): HTTPS to SAMBA / SAMBA Bridge from any network, with the
// server's key PINNED by the link (no CA), and the address picked by "happy eyeballs".
// See D:\SOFTWARE 2\SOFTWARE GEMINI EDITS\PLAN-SAMBA-CONEXION-DIRECTA.md
//
// Pin format: "sha256/<base64url of SHA-256(SubjectPublicKeyInfo DER)>" (padding optional).
// Pinning the SPKI (not the whole certificate) lets SAMBA renew the cert with the same key without
// breaking links already handed out.
// =============================================================================

/// SHA-256 of the SubjectPublicKeyInfo inside an X.509 certificate (DER), as base64url without padding.
/// Returns null if the DER cannot be walked.
String? spkiSha256(Uint8List der) {
  try {
    final r = _Der(der);
    final cert = r.enter(0);           // Certificate ::= SEQUENCE
    final tbs  = r.enter(cert);        // tbsCertificate ::= SEQUENCE
    var p = tbs;
    if (der[p] == 0xA0) p = r.skip(p); // [0] version (optional)
    p = r.skip(p);                     // serialNumber
    p = r.skip(p);                     // signature AlgorithmIdentifier
    p = r.skip(p);                     // issuer
    p = r.skip(p);                     // validity
    p = r.skip(p);                     // subject
    final end = r.skip(p);             // subjectPublicKeyInfo (whole TLV)
    final spki = der.sublist(p, end);
    return _b64u(sha256.convert(spki).bytes);
  } catch (_) {
    return null;
  }
}

String _b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');

/// Normalises "sha256/AbC..=" → "AbC.." (base64url, no padding). Accepts standard base64 too.
String normalizePin(String pin) {
  var s = pin.trim();
  if (s.toLowerCase().startsWith('sha256/')) s = s.substring(7);
  return s.replaceAll('=', '').replaceAll('+', '-').replaceAll('/', '_');
}

class _Der {
  final Uint8List b;
  _Der(this.b);
  // Returns [headerLen, contentLen] for the TLV at [p].
  List<int> _hdr(int p) {
    var i = p + 1;
    var len = b[i++];
    if (len & 0x80 != 0) {
      final n = len & 0x7F;
      if (n == 0 || n > 4) throw const FormatException('DER length');
      len = 0;
      for (var k = 0; k < n; k++) { len = (len << 8) | b[i++]; }
    }
    return [i - p, len];
  }
  int enter(int p) => p + _hdr(p)[0];              // first child of a constructed TLV
  int skip(int p) { final h = _hdr(p); return p + h[0] + h[1]; }
}

/// HTTP client that accepts ONLY a server whose SPKI hash matches [pin]. Trusted roots are disabled on purpose,
/// so even a CA-valid certificate goes through the pin check (a valid cert for the wrong key must not pass).
class PinnedClient {
  final String pin;           // normalised
  bool pinMismatch = false;   // set when a server answered with another key
  late final http.Client client;

  PinnedClient(String rawPin) : pin = normalizePin(rawPin) {
    final ctx = SecurityContext(withTrustedRoots: false);
    final hc = HttpClient(context: ctx)
      ..connectionTimeout = const Duration(seconds: 5)
      ..badCertificateCallback = (X509Certificate cert, String host, int port) {
        final got = spkiSha256(cert.der);
        final ok = got != null && got == pin;
        if (!ok) {
          pinMismatch = true;
          debugPrint('[SambaAir] remoto: huella NO coincide en $host:$port (esperada $pin, recibida $got)');
        }
        return ok;
      };
    client = IOClient(hc);
  }

  void close() => client.close();
}

class RemotePick {
  final Uri base;   // e.g. https://[2800::1]:8443/whip/
  const RemotePick(this.base);
}

/// Tries every URL of the link ("happy eyeballs": IPv6 first, the rest staggered by [stagger]) and returns the first
/// one whose TLS handshake passes the pin. Any HTTP answer (even 401/404/405) counts: what matters is reaching SAMBA
/// with the right key. Throws a readable error if none works.
Future<RemotePick> pickRemote(List<String> urls, PinnedClient pc,
    {Duration stagger = const Duration(milliseconds: 300),
     Duration perTry = const Duration(seconds: 6)}) async {
  if (urls.isEmpty) throw Exception('El link no trae direcciones remotas');
  final ordered = [...urls]..sort((a, b) => (_isV6(b) ? 1 : 0) - (_isV6(a) ? 1 : 0));
  final done = Completer<RemotePick>();
  final errors = <String, Object>{};
  var pending = ordered.length;

  for (var i = 0; i < ordered.length; i++) {
    final u = ordered[i];
    Future.delayed(stagger * i, () async {
      if (done.isCompleted) return;
      try {
        final base = Uri.parse(u.endsWith('/') ? u : '$u/');
        if (base.scheme != 'https') throw Exception('no es https');
        await pc.client.get(base).timeout(perTry);
        if (!done.isCompleted) done.complete(RemotePick(base));
      } catch (e) {
        errors[u] = e;
      } finally {
        pending--;
        if (pending == 0 && !done.isCompleted) {
          done.completeError(Exception(_explain(ordered, errors, pc.pinMismatch)));
        }
      }
    });
  }
  return done.future;
}

bool _isV6(String u) => Uri.tryParse(u)?.host.contains(':') ?? false;

String _explain(List<String> urls, Map<String, Object> errors, bool pinMismatch) {
  if (pinMismatch) {
    return 'El servidor no es el SAMBA del link (la huella no coincide). Pedí un link nuevo.';
  }
  final allV6 = urls.every(_isV6);
  if (allV6) {
    return 'SAMBA solo es alcanzable por IPv6 y este celular/red no llega por IPv6. '
        'Probá con otra red móvil o pedí que SAMBA abra el puerto IPv4.';
  }
  return 'No se pudo llegar a SAMBA desde esta red (${errors.length} direcciones probadas). '
      '¿SAMBA tiene el modo remoto activo y el link vigente?';
}
