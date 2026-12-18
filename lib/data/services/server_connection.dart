/// Where the Soliton server is, and the token to use with it.
class ServerConnection {
  const ServerConnection({required this.baseUri, required this.token});

  /// Parses what the user typed. Adds `https://` when no scheme is given
  /// and drops a trailing slash. Returns null if [address] isn't a usable
  /// http(s) address or [token] is empty.
  static ServerConnection? parse(String address, String token) {
    var text = address.trim();
    if (text.isEmpty || token.trim().isEmpty) return null;
    if (!text.contains('://')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https')) || uri.host.isEmpty) {
      return null;
    }
    final path = uri.path.endsWith('/') ? uri.path.substring(0, uri.path.length - 1) : uri.path;
    return ServerConnection(
      baseUri: Uri(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
        path: path,
      ),
      token: token.trim(),
    );
  }

  /// E.g. `https://runs.example.com` (or with a path, behind a proxy).
  final Uri baseUri;
  final String token;

  /// The address as shown to the user.
  String get address => baseUri.toString();

  /// Plain http: fine on your own network, but the token travels unencrypted.
  bool get isInsecure => baseUri.isScheme('http');

  /// Whether the server is on this computer or a private network: loopback,
  /// private and link-local addresses (IPv4 and IPv6), Tailscale's range,
  /// `.local`/`.localhost`/`.lan`/`.home.arpa` names and bare host names.
  /// Only a guess from the address (a public name can point at a private
  /// address), used to warn before sending the token over plain http to
  /// anywhere else: the app's own HTTP client ignores Android's cleartext
  /// rules and Apple's ATS, so nothing else stops it.
  bool get isOnLocalNetwork => isLocalHost(baseUri.host);

  /// See [isOnLocalNetwork].
  static bool isLocalHost(String host) {
    final h = host.toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
    if (h.isEmpty) return false;
    if (h == 'localhost' || !h.contains('.') && !h.contains(':')) return true;
    for (final suffix in const ['.local', '.localhost', '.lan', '.home.arpa', '.internal']) {
      if (h.endsWith(suffix)) return true;
    }
    final v4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(h);
    if (v4 != null) {
      final [a, b, ...] = [for (var i = 1; i <= 4; i++) int.parse(v4[i]!)];
      return a == 10 ||
          a == 127 ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168) ||
          (a == 169 && b == 254) ||
          (a == 100 && b >= 64 && b <= 127); // Tailscale and other CGNAT.
    }
    if (h.contains(':')) {
      return h == '::1' ||
          h.startsWith('fc') ||
          h.startsWith('fd') ||
          RegExp(r'^fe[89ab]').hasMatch(h);
    }
    return false;
  }

  /// `<base>/api<path>`, e.g. `/runs/x` → `https://host/api/runs/x`.
  Uri api(String path, [Map<String, String>? query]) =>
      baseUri.replace(path: '${baseUri.path}/api$path', queryParameters: query);

  /// The live-updates WebSocket (`ws://` or `wss://`).
  Uri get liveUri => api('/live').replace(scheme: baseUri.isScheme('https') ? 'wss' : 'ws');

  @override
  bool operator ==(Object other) =>
      other is ServerConnection && other.baseUri == baseUri && other.token == token;

  @override
  int get hashCode => Object.hash(baseUri, token);
}
