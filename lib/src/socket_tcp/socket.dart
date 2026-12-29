import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'package:moxxmpp/src/socket_tcp/events.dart';
import 'package:moxxmpp/src/socket_tcp/record.dart';
import 'package:moxxmpp/src/socket_tcp/rfc_2782.dart';

/// Opens a plain TCP socket to [host]:[port].
///
/// Injected by apps that need SOCKS5 / Tor (Conversations-style unified
/// network path) so every XMPP hop goes through the same connector.
typedef TcpSocketConnect =
    Future<Socket> Function(String host, int port, {Duration? timeout});

/// Upgrades a plain [Socket] to TLS (inject when connectSocket returns a
/// wrapper that [SecureSocket.secure] cannot unwrap).
typedef TcpSocketSecure =
    Future<SecureSocket> Function(
      Socket socket, {
      dynamic host,
      List<String>? supportedProtocols,
      bool Function(X509Certificate certificate)? onBadCertificate,
    });

/// TCP socket implementation for XmppConnection
class TCPSocketWrapper extends BaseSocketWrapper {
  TCPSocketWrapper(
    this._logIncomingOutgoing, {
    this.directFirst = false,
    TcpSocketConnect? connectSocket,
    TcpSocketSecure? secureSocket,
  }) : _connectSocket = connectSocket ?? defaultTcpConnect,
       _secureSocket = secureSocket ?? defaultTcpSecure;

  /// Probe the domain before disclosing it to a third-party SRV resolver.
  final bool directFirst;
  int _generation = 0;

  /// Default direct connect (no proxy).
  static Future<Socket> defaultTcpConnect(
    String host,
    int port, {
    Duration? timeout,
  }) => Socket.connect(host, port, timeout: timeout);

  /// Default TLS upgrade for a real `dart:io` [Socket].
  static Future<SecureSocket> defaultTcpSecure(
    Socket socket, {
    dynamic host,
    List<String>? supportedProtocols,
    bool Function(X509Certificate certificate)? onBadCertificate,
  }) => SecureSocket.secure(
    socket,
    host: host,
    supportedProtocols: supportedProtocols,
    onBadCertificate: onBadCertificate,
  );

  /// Flag controlling whether incoming/outgoing data is logged or not.
  final bool _logIncomingOutgoing;

  /// How plain TCP sockets are opened (direct or proxied).
  final TcpSocketConnect _connectSocket;

  /// How plain sockets are upgraded to TLS.
  final TcpSocketSecure _secureSocket;

  /// The underlying Socket/SecureSocket instance.
  Socket? _socket;

  /// Indicates that we expect a socket closure.
  bool _expectSocketClosure = false;

  /// The stream of incoming data from the socket.
  final StreamController<String> _dataStream = StreamController.broadcast();

  /// The stream of outgoing (TCPSocketWrapper -> XmppConnection) events.
  final StreamController<XmppSocketEvent> _eventStream =
      StreamController.broadcast();

  /// A subscription on the socket's data stream.
  StreamSubscription<dynamic>? _socketSubscription;

  /// Logger
  final Logger _log = Logger('TCPSocketWrapper');

  /// Indiacted whether the connection is secure.
  bool _secure = false;

  @override
  bool isSecure() => _secure;

  @override
  bool whitespacePingAllowed() => true;

  @override
  bool managesKeepalives() => false;

  /// Allow the socket to be destroyed by cancelling internal subscriptions.
  void destroy() => close();

  /// Called on connect to perform a SRV query against [domain]. If [dnssec] is true,
  /// then DNSSEC validation should be performed.
  ///
  /// Returns a list of SRV records. If none are available or an error occured, an empty
  /// list is returned.
  @visibleForOverriding
  Future<List<MoxSrvRecord>> srvQuery(String domain, bool dnssec) async {
    return <MoxSrvRecord>[];
  }

  /// Called when we encounter a certificate we cannot verify. [certificate] refers to the certificate
  /// in question, while [domain] refers to the domain we try to validate the certificate against.
  ///
  /// Return true if the certificate should be accepted. Return false if it should be rejected.
  @visibleForOverriding
  bool onBadCertificate(dynamic certificate, String domain) {
    return false;
  }

  Future<bool> _discover(
    String domain,
    int generation, {
    required bool tls,
  }) async {
    final service = tls ? '_xmpps-client' : '_xmpp-client';
    final records = await srvQuery('$service._tcp.$domain', false);
    if (generation != _generation) return false;
    var tlsFailed = false;
    for (final srv in records.toList()..sort(srvRecordSortComparator)) {
      if (generation != _generation) return false;
      if (!tls && directFirst && srv.target == domain && srv.port == 5222) {
        continue;
      }
      try {
        if (await _dial(
          srv.target,
          srv.port,
          generation,
          tlsHost: tls ? domain : null,
        )) {
          return true;
        }
      } on HandshakeException {
        tlsFailed = true;
      }
    }
    if (tlsFailed && generation == _generation) {
      _eventStream.add(XmppSocketTLSFailedEvent());
    }
    return false;
  }

  Future<bool> _dial(
    String host,
    int port,
    int generation, {
    String? tlsHost,
  }) async {
    Socket? socket;
    try {
      socket = await _connectSocket(
        host,
        port,
        timeout: const Duration(seconds: 5),
      );
      if (generation != _generation) return false;
      if (tlsHost != null) {
        socket = await _secureSocket(
          socket,
          host: tlsHost,
          supportedProtocols: const [xmppClientALPNId],
          onBadCertificate: (cert) => onBadCertificate(cert, tlsHost),
        );
        if (generation != _generation) return false;
      }
      _socket = socket;
      socket = null;
      _secure = tlsHost != null;
      _setupStreams();
      return true;
    } on Exception catch (e) {
      if (tlsHost != null && e is HandshakeException) rethrow;
      _log.finest('Connection failed: $e');
      return false;
    } finally {
      socket?.destroy();
    }
  }

  @override
  Future<bool> secure(String domain) async {
    if (_secure) {
      _log.warning('Connection is already marked as secure. Doing nothing');
      return true;
    }

    if (_socket == null) {
      _log.severe('Failed to secure socket since _socket is null');
      return false;
    }

    final plain = _socket!;
    try {
      // The socket is closed during the entire process
      _expectSocketClosure = true;

      // Do NOT cancel [_socketSubscription] before securing. Cancelling the
      // subscription on a dart:io [Socket] closes the socket, and the handshake
      // below then fails with
      //   HandshakeException: Connection terminated during handshake
      // for every server that needs STARTTLS. Reproduced outside Flutter:
      // cancelling first fails, leaving it alone succeeds. This was introduced
      // by 906be01 (the WebSocket-transport commit, which never reaches this
      // code), so plain TCP logins stopped working while nothing else changed.
      // [_expectSocketClosure] plus the detach inside `SecureSocket.secure` is
      // what master does, and it is enough; `_setupStreams` re-subscribes below.

      // Pass [domain] as TLS host/SNI. Required when the TCP peer is a SOCKS
      // proxy (remote address is 127.0.0.1) — same as direct-TLS connect above.
      final upgraded = await _secureSocket(
        plain,
        host: domain,
        supportedProtocols: const [xmppClientALPNId],
        onBadCertificate: (cert) => onBadCertificate(cert, domain),
      );

      if (!identical(plain, _socket)) {
        upgraded.destroy();
        return false;
      }
      _socket = upgraded;
      _secure = true;
      _setupStreams();
      return true;
    } on Exception catch (e) {
      if (!identical(plain, _socket)) return false;
      _log.severe('Failed to secure socket: $e');

      if (e is HandshakeException) {
        _eventStream.add(XmppSocketTLSFailedEvent());
      }

      return false;
    }
  }

  void _setupStreams() {
    if (_socket == null) {
      _log.severe('Failed to setup streams as _socket is null');
      return;
    }

    final socket = _socket!;
    _expectSocketClosure = false;
    var ended = false;

    // Read EOF, a transport error and IOSink.done may all report the same
    // loss. Old sockets can finish after STARTTLS or a reconnect.
    void finish([Object? error]) {
      if (ended || !identical(socket, _socket)) return;
      ended = true;
      if (error != null && !_expectSocketClosure) {
        _log.severe(error.toString());
        _eventStream.add(XmppSocketErrorEvent(error));
      } else {
        _eventStream.add(XmppSocketClosureEvent(_expectSocketClosure));
      }
    }

    // A TCP read can end in the middle of a UTF-8 code point. Give each
    // socket its own incremental decoder so partial bytes never cross streams.
    _socketSubscription = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .listen(
          (data) {
            if (ended || !identical(socket, _socket)) return;
            if (_logIncomingOutgoing) _log.finest('<== $data');
            _dataStream.add(data);
          },
          onError: finish,
          onDone: finish,
        );
    // ignore: implicit_dynamic_parameter
    socket.done.then((_) => finish(), onError: finish);
  }

  @override
  Future<bool> connect(String domain, {String? host, int? port}) async {
    close();
    final generation = _generation;
    if (host != null && port != null) return _dial(host, port, generation);
    if (directFirst && await _dial(domain, 5222, generation)) return true;
    if (generation != _generation) return false;
    if (await _discover(domain, generation, tls: true)) return true;
    if (generation != _generation) return false;
    if (await _discover(domain, generation, tls: false)) return true;
    if (generation != _generation || directFirst) return false;
    return _dial(domain, 5222, generation);
  }

  @override
  void close() {
    _generation++;
    _expectSocketClosure = true;
    _secure = false;
    final socket = _socket;
    _socket = null;
    _socketSubscription?.cancel();
    _socketSubscription = null;
    try {
      socket?.close();
    } catch (e) {
      _log.warning('Closing socket threw exception: $e');
    }
  }

  @override
  Stream<String> getDataStream() => _dataStream.stream;

  @override
  Stream<XmppSocketEvent> getEventStream() => _eventStream.stream;

  @override
  bool write(String data) {
    if (_socket == null) {
      return false;
    }

    if (_logIncomingOutgoing) {
      _log.finest('==> $data');
    }

    try {
      _socket!.write(data);
      return true;
    } catch (e) {
      _log.severe(e);
      _eventStream.add(XmppSocketErrorEvent(e));
      return false;
    }
  }

  @override
  void prepareDisconnect() {}
}
