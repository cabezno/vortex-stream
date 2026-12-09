import 'dart:convert';

// =============================================================================
// ConnectionConfig — parsed from the QR JSON produced by VortexEngine
//
// QR format (all fields optional except "app"):
// {
//   "v": 1,
//   "app": "vortexcam",
//   "host": "VortexEngine",
//   "wifi":  { "ssid": "VortexHotspot", "password": "vortex1234" },  // only when PC hotspot active
//   "whip":  { "url": "http://192.168.x.x:8080/whip/" },
//   "srt":   { "host": "192.168.x.x", "port": 9000, "latencyMs": 80 },
//   "rtmp":  { "url": "rtmp://192.168.x.x:1935/live/vortexcam" },
//   "video": { "codec": "h264", "w": 1920, "h": 1080, "fps": 60, "maxKbps": 8000 }
// }
//
// Layers:
//   wifi  = NETWORK layer — how to reach the PC's network (optional, hotspot only)
//   whip/srt/rtmp = TRANSPORT layer — how to send video (can coexist, user/auto picks one)
// =============================================================================

enum Transport { whip, srt, rtmp, omt, sbl }

/// Network layer — credentials for the PC's WiFi hotspot.
/// Present only when VortexEngine is running its own hotspot.
/// The app connects to this network BEFORE initiating the video transport.
class WifiConfig {
  final String ssid;
  final String password;
  const WifiConfig({required this.ssid, required this.password});
}

class SblConfig {
  final String host;
  final int    port;       // default 8890
  final String sourceName;
  const SblConfig({required this.host, this.port = 8890, this.sourceName = 'ZambaAir'});
}

class OmtConfig {
  final int    port;
  final int    quality;   // 0=Low 1=Med 2=High
  const OmtConfig({this.port = 5960, this.quality = 2});
}

/// WHIP. [url] is the LAN address (v1). Link v2 adds the REMOTE side: [urls] (IPv6 first, then public IPv4, all
/// https), a Bearer [token], the server key [pin] ("sha256/<base64url SPKI>"), expiry [exp] (unix s) and [role].
/// See PLAN-SAMBA-CONEXION-DIRECTA.md — «Formato de link remoto v2».
class WhipConfig {
  final String       url;
  final List<String> urls;
  final String?      token;
  final String?      pin;
  final int?         exp;
  final String       role;
  const WhipConfig({
    required this.url,
    this.urls  = const [],
    this.token,
    this.pin,
    this.exp,
    this.role  = 'cam',
  });

  /// Remote mode needs all three: somewhere to go, a key to check, a token to show.
  bool get isRemote => urls.isNotEmpty && pin != null && token != null;
  bool get expired  => exp != null && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp!;
}

class SrtConfig {
  final String host;
  final int    port;
  final int    latencyMs;
  const SrtConfig({required this.host, required this.port, this.latencyMs = 80});
}

class RtmpConfig {
  final String url;
  const RtmpConfig({required this.url});
}

class VideoConfig {
  final String codec;
  final int    width;
  final int    height;
  final int    fps;
  final int    maxKbps;
  const VideoConfig({
    this.codec   = 'h264',
    this.width   = 1920,
    this.height  = 1080,
    this.fps     = 60,
    this.maxKbps = 8000,
  });
}

class ConnectionConfig {
  final String     host;
  final WifiConfig? wifi;   // network layer (optional, only with PC hotspot)
  final WhipConfig? whip;
  final SrtConfig?  srt;
  final RtmpConfig? rtmp;
  final OmtConfig?  omt;
  final SblConfig?  sbl;
  final VideoConfig video;

  const ConnectionConfig({
    required this.host,
    this.wifi,
    this.whip,
    this.srt,
    this.rtmp,
    this.omt,
    this.sbl,
    this.video = const VideoConfig(),
  });

  /// Returns the preferred transport: SBL > OMT > SRT > WHIP > RTMP
  Transport get preferredTransport {
    if (sbl  != null) return Transport.sbl;
    if (omt  != null) return Transport.omt;
    if (srt  != null) return Transport.srt;
    if (whip != null) return Transport.whip;
    if (rtmp != null) return Transport.rtmp;
    return Transport.whip;
  }

  bool get hasWifi => wifi != null;
  bool get hasSrt  => srt  != null;
  bool get hasWhip => whip != null;
  bool get hasRtmp => rtmp != null;
  bool get hasOmt  => omt  != null;
  bool get hasSbl  => sbl  != null;

  /// Available video transports (network layer not included).
  List<Transport> get availableTransports => [
    if (hasSbl)  Transport.sbl,
    if (hasOmt)  Transport.omt,
    if (hasSrt)  Transport.srt,
    if (hasWhip) Transport.whip,
    if (hasRtmp) Transport.rtmp,
  ];

  static ConnectionConfig? tryParse(String raw) {
    // Plain srt:// URL — emitted by VortexEngine SRT QR codes
    final trimmed = raw.trim();
    if (trimmed.startsWith('srt://')) {
      try {
        final uri  = Uri.parse(trimmed);
        final host = uri.host;
        final port = uri.hasPort ? uri.port : 8890;
        if (host.isNotEmpty) {
          return ConnectionConfig(
            host: host,
            srt:  SrtConfig(host: host, port: port),
          );
        }
      } catch (_) {}
      return null;
    }

    // Shareable remote link (WhatsApp / mail): sambaair://j/<base64url of the same JSON as the QR>
    var jsonText = raw;
    if (trimmed.toLowerCase().startsWith('sambaair://j/')) {
      try {
        var b = trimmed.substring('sambaair://j/'.length).split(RegExp(r'[?#]')).first;
        b = b.padRight(b.length + (4 - b.length % 4) % 4, '=');
        jsonText = utf8.decode(base64Url.decode(b));
      } catch (_) {
        return null;
      }
    }

    try {
      final j = jsonDecode(jsonText);
      if (j is! Map || (j['app'] != 'vortexcam' && j['app'] != 'samba-air')) return null;

      WifiConfig? wifi;
      WhipConfig? whip;
      SrtConfig?  srt;
      RtmpConfig? rtmp;
      OmtConfig?  omt;
      SblConfig?  sbl;

      if (j['wifi'] is Map) {
        final ssid = (j['wifi']['ssid'] ?? '').toString();
        final pass = (j['wifi']['password'] ?? '').toString();
        if (ssid.isNotEmpty) wifi = WifiConfig(ssid: ssid, password: pass);
      }
      if (j['whip'] is Map) {
        final w    = j['whip'] as Map;
        final url  = (w['url'] ?? '').toString();
        // Remote URLs: only https (a remote link never falls back to plain HTTP).
        final urls = (w['urls'] is List)
            ? (w['urls'] as List).map((e) => e.toString()).where((u) => u.startsWith('https://')).toList()
            : <String>[];
        final token = (w['token'] ?? '').toString();
        final pin   = (w['fp'] ?? '').toString();
        if (url.isNotEmpty || urls.isNotEmpty) {
          whip = WhipConfig(
            url:   url.isNotEmpty ? url : urls.first,
            urls:  urls,
            token: token.isNotEmpty ? token : null,
            pin:   pin.isNotEmpty ? pin : null,
            exp:   (w['exp'] as num?)?.toInt(),
            role:  (w['role'] ?? 'cam').toString(),
          );
        }
      }
      if (j['srt'] is Map) {
        final host = (j['srt']['host'] ?? '').toString();
        final port = (j['srt']['port'] as num?)?.toInt() ?? 8890;
        final lat  = (j['srt']['latencyMs'] as num?)?.toInt() ?? 80;
        if (host.isNotEmpty) srt = SrtConfig(host: host, port: port, latencyMs: lat);
      }
      if (j['rtmp'] is Map) {
        final url = (j['rtmp']['url'] ?? '').toString();
        if (url.isNotEmpty) rtmp = RtmpConfig(url: url);
      }

      if (j['omt'] is Map) {
        final port    = (j['omt']['port']    as num?)?.toInt() ?? 5960;
        final quality = (j['omt']['quality'] as num?)?.toInt() ?? 2;
        omt = OmtConfig(port: port, quality: quality);
      }

      if (j['sbl'] is Map) {
        final host = (j['sbl']['host'] ?? '').toString();
        final port = (j['sbl']['port'] as num?)?.toInt() ?? 8890;
        final name = (j['sbl']['name'] ?? 'ZambaAir').toString();
        if (host.isNotEmpty) sbl = SblConfig(host: host, port: port, sourceName: name);
      }

      if (whip == null && srt == null && rtmp == null && omt == null && sbl == null) return null;

      final v = j['video'] is Map ? j['video'] as Map : <String, dynamic>{};
      final video = VideoConfig(
        codec:   (v['codec'] ?? 'h264').toString(),
        width:   (v['w']  as num?)?.toInt() ?? 1920,
        height:  (v['h']  as num?)?.toInt() ?? 1080,
        fps:     (v['fps'] as num?)?.toInt() ?? 60,
        maxKbps: (v['maxKbps'] as num?)?.toInt() ?? 8000,
      );

      return ConnectionConfig(
        host:  (j['host'] ?? 'ZAMBA').toString(),
        wifi:  wifi,
        whip:  whip,
        srt:   srt,
        rtmp:  rtmp,
        omt:   omt,
        sbl:   sbl,
        video: video,
      );
    } catch (_) {
      return null;
    }
  }

  /// Create a WHIP-only config from a manual URL entry
  static ConnectionConfig fromWhipUrl(String url) => ConnectionConfig(
    host: 'Manual',
    whip: WhipConfig(url: url),
  );

  /// Create an SRT config from manual IP entry
  // Manual SRT is a LAN link like SBL: ask for MAXIMUM quality (4K @ 30 Mbps). The native encoder walks down its
  // ladder (1080p/720p/540p, with the bitrate) if the phone can't — a Galaxy A10 settles at 1080p @ 16 Mbps. The
  // default VideoConfig (1080p @ 8 Mbps) left a 4K-capable phone at 1080p (2026-10-03). A config that comes from
  // SAMBA's QR keeps its own `video`.
  static ConnectionConfig fromSrtIp(String ip, {int port = 8890}) => ConnectionConfig(
    host:  'Manual',
    srt:   SrtConfig(host: ip, port: port),
    video: const VideoConfig(width: 3840, height: 2160, maxKbps: 30000),
  );

  /// Create an RTMP config from manual URL entry
  static ConnectionConfig fromRtmpUrl(String url) => ConnectionConfig(
    host: 'Manual',
    rtmp: RtmpConfig(url: url),
  );

  /// Create an SBL config from manual IP entry (host = SAMBA's IP: the log goes there too)
  static ConnectionConfig fromSblIp(String ip, {int port = 8890, String sourceName = 'SambaAir'}) => ConnectionConfig(
    host: ip,
    sbl:  SblConfig(host: ip, port: port, sourceName: sourceName),
  );

  /// Create an OMT config from manual entry: the phone listens on [port], SAMBA connects to it
  static ConnectionConfig fromOmtPort(int port) => ConnectionConfig(
    host: 'Manual',
    omt:  OmtConfig(port: port),
  );
}
