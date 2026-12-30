import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Validate every address from the lookup before pinning one for this request.
bool isPublicLegadoAddress(InternetAddress ip) {
  final bytes = ip.rawAddress;
  if (ip.isLoopback || ip.isMulticast || ip.isLinkLocal) return false;
  if (ip.type == InternetAddressType.IPv6) {
    // Global unicast only, excluding special-use, documentation and 6to4.
    return bytes[0] & 0xe0 == 0x20 &&
        !(bytes[0] == 0x20 &&
            bytes[1] == 1 &&
            (bytes[2] < 2 || bytes[2] == 0x0d && bytes[3] == 0xb8)) &&
        !(bytes[0] == 0x20 && bytes[1] == 2);
  }
  final a = bytes[0], b = bytes[1], c = bytes[2];
  return !(a == 0 ||
      a == 10 ||
      a == 127 ||
      a >= 224 ||
      a == 100 && b >= 64 && b < 128 ||
      a == 169 && b == 254 ||
      a == 172 && b >= 16 && b < 32 ||
      a == 192 && (b == 168 || b == 0 && (c == 0 || c == 2)) ||
      a == 198 && (b == 18 || b == 19 || b == 51 && c == 100) ||
      a == 203 && b == 0 && c == 113);
}

http.Client createPinnedLegadoClient(
  InternetAddress address, {
  Duration timeout = const Duration(seconds: 10),
}) {
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, proxyHost, proxyPort) =>
        Socket.startConnect(address, uri.port);
  return IOClient(client);
}
