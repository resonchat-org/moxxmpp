import 'dart:async';

import 'package:meta/meta.dart';
import 'package:synchronized/synchronized.dart';

import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/result.dart';
import 'package:moxxmpp/src/util/wait.dart';
import 'package:moxxmpp/src/xeps/xep_0030/cache.dart';
import 'package:moxxmpp/src/xeps/xep_0030/errors.dart';
import 'package:moxxmpp/src/xeps/xep_0030/helpers.dart';
import 'package:moxxmpp/src/xeps/xep_0030/types.dart';
import 'package:moxxmpp/src/xeps/xep_0115.dart';

/// Callback that is called when a disco#info requests is received on a given node.
typedef DiscoInfoRequestCallback = Future<DiscoInfo> Function();

/// Callback that is called when a disco#items requests is received on a given node.
typedef DiscoItemsRequestCallback = Future<List<DiscoItem>> Function();

/// This manager implements XEP-0030 by providing a way of performing disco#info and
/// disco#items requests and answering those requests.
/// A caching mechanism is also provided.
class DiscoManager extends XmppManagerBase {
  /// [identities] is a list of disco identities that should be added by default
  /// to a disco#info response.
  DiscoManager(List<Identity> identities)
    : _identities = List<Identity>.from(identities),
      super(discoManager);

  /// Our features
  final List<String> _features = List.empty(growable: true);

  /// Disco identities that we advertise
  final List<Identity> _identities;

  /// Map full JID to Disco Info
  final Map<DiscoCacheKey, DiscoInfo> _discoInfoCache = {};

  /// Server + component disco#info from the last [performDiscoSweep]
  /// (Conversations `DiscoManager.getServerItems`).
  final Map<JID, DiscoInfo> _serverItems = {};

  // Replace the trackers on a fresh stream. A late response from the
  // previous stream must never complete a newer query for the same JID.
  var _discoInfoTracker =
      WaitForTracker<DiscoCacheKey, Result<StanzaError, DiscoInfo>>();
  var _discoItemsTracker =
      WaitForTracker<DiscoCacheKey, Result<StanzaError, List<DiscoItem>>>();
  Future<Result<DiscoError, List<DiscoInfo>>>? _sweep;
  bool _complete = false;

  /// Cache lock
  final Lock _cacheLock = Lock();

  /// disco#info callbacks: node -> Callback
  final Map<String, DiscoInfoRequestCallback> _discoInfoCallbacks = {};

  /// disco#items callbacks: node -> Callback
  final Map<String, DiscoItemsRequestCallback> _discoItemsCallbacks = {};

  /// The list of identities that are registered.
  List<Identity> get identities => _identities;

  /// The list of disco features that are registered.
  List<String> get features => _features;

  /// Disco#info for the user server and each disco#items child from the last
  /// sweep. Empty until [performDiscoSweep] succeeds.
  Map<JID, DiscoInfo> get serverItems => Map.unmodifiable(_serverItems);

  /// MUC hosts suitable for public room listing (Conversations
  /// `MultiUserChatManager.getServices`): `conference/text` + MUC, not IRC
  /// gateways.
  List<JID> get mucServices {
    final out = <JID>[];
    for (final entry in _serverItems.entries) {
      final info = entry.value;
      final jid = info.jid ?? entry.key;
      final hasMuc = info.features.contains(mucXmlns);
      final isText = info.identities.any(
        (i) => i.category == 'conference' && i.type == 'text',
      );
      final isIrc = info.identities.any(
        (i) => i.category == 'conference' && i.type == 'irc',
      );
      final isGateway = info.features.contains('jabber:iq:gateway');
      if (hasMuc && isText && !isIrc && !isGateway) {
        out.add(jid);
      }
    }
    return out;
  }

  @visibleForTesting
  WaitForTracker<DiscoCacheKey, Result<StanzaError, DiscoInfo>>
  get infoTracker => _discoInfoTracker;

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      tagName: 'query',
      tagXmlns: discoInfoXmlns,
      stanzaTag: 'iq',
      callback: _onDiscoInfoRequest,
    ),
    StanzaHandler(
      tagName: 'query',
      tagXmlns: discoItemsXmlns,
      stanzaTag: 'iq',
      callback: _onDiscoItemsRequest,
    ),
  ];

  @override
  List<String> getDiscoFeatures() => [discoInfoXmlns, discoItemsXmlns];

  @override
  Future<bool> isSupported() async => true;

  @override
  Future<void> onXmppEvent(XmppEvent event) async {
    if (event is StreamNegotiationsDoneEvent) {
      if (event.resumed) return;

      final infos = _discoInfoTracker;
      final items = _discoItemsTracker;
      _discoInfoTracker = WaitForTracker();
      _discoItemsTracker = WaitForTracker();
      _sweep = null;
      _complete = false;
      _discoInfoCache.clear();
      _serverItems.clear();
      await infos.resolveAll(Result(UnknownDiscoError()));
      await items.resolveAll(Result(UnknownDiscoError()));
    }
  }

  /// Register a callback [callback] for a disco#info query on [node].
  void registerInfoCallback(String node, DiscoInfoRequestCallback callback) {
    _discoInfoCallbacks[node] = callback;
  }

  void unregisterInfoCallback(String node) => _discoInfoCallbacks.remove(node);

  /// Register a callback [callback] for a disco#items query on [node].
  void registerItemsCallback(String node, DiscoItemsRequestCallback callback) {
    _discoItemsCallbacks[node] = callback;
  }

  /// Add a [DiscoCacheKey]-[DiscoInfo] pair [discoInfoEntry] to the internal cache.
  Future<void> addCachedDiscoInfo(
    MapEntry<DiscoCacheKey, DiscoInfo> discoInfoEntry,
  ) async {
    await _cacheLock.synchronized(() {
      _discoInfoCache[discoInfoEntry.key] = discoInfoEntry.value;
    });
  }

  /// Adds a list of features to the possible disco info response.
  /// This function only adds features that are not already present in the disco features.
  void removeFeatures(List<String> features) =>
      _features.removeWhere(features.contains);

  void addFeatures(List<String> features) {
    for (final feat in features) {
      if (!_features.contains(feat)) {
        _features.add(feat);
      }
    }
  }

  /// Adds a list of identities to the possible disco info response.
  /// This function only adds features that are not already present in the disco features.
  void addIdentities(List<Identity> identities) {
    for (final identity in identities) {
      if (!_identities.contains(identity)) {
        _identities.add(identity);
      }
    }
  }

  /// Returns the [DiscoInfo] object that would be used as the response to a disco#info
  /// query against our bare JID with no node. The results node attribute is set
  /// to [node].
  DiscoInfo getDiscoInfo(String? node) {
    return DiscoInfo(_features, _identities, const [], node, null);
  }

  Future<StanzaHandlerData> _onDiscoInfoRequest(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    if (stanza.type != 'get') return state;

    final query = stanza.firstTag('query', xmlns: discoInfoXmlns)!;
    final node = query.attributes['node'] as String?;

    if (_discoInfoCallbacks.containsKey(node)) {
      // We can now assume that node != null
      final result = await _discoInfoCallbacks[node]!();
      await reply(state, 'result', [result.toXml()]);

      return state..done = true;
    }

    await reply(state, 'result', [getDiscoInfo(node).toXml()]);

    return state..done = true;
  }

  Future<StanzaHandlerData> _onDiscoItemsRequest(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    if (stanza.type != 'get') return state;

    final query = stanza.firstTag('query', xmlns: discoItemsXmlns)!;
    final node = query.attributes['node'] as String?;
    if (_discoItemsCallbacks.containsKey(node)) {
      final result = await _discoItemsCallbacks[node]!();
      await reply(state, 'result', [
        XMLNode.xmlns(
          tag: 'query',
          xmlns: discoItemsXmlns,
          attributes: <String, String>{'node': node!},
          children: result.map((item) => item.toXml()).toList(),
        ),
      ]);

      return state..done = true;
    }

    return state;
  }

  // Resolve every waiter even on transport exceptions or malformed XML.
  Future<Result<StanzaError, T>> _query<T>(
    Future<Result<StanzaError, T>> Function() request,
  ) async {
    try {
      return await request();
    } catch (error) {
      logger.warning('Discovery request failed', error);
      return Result(UnknownDiscoError());
    }
  }

  /// Send a disco#info query to [entity]. If [node] is specified, then the disco#info
  /// request will be directed against that one node of [entity].
  ///
  /// [shouldEncrypt] indicates to possible end-to-end encryption implementations whether
  /// the request should be encrypted (true) or not (false).
  ///
  /// Set [shouldCache] to false for a fresh query that neither reads nor
  /// populates the cache, including requests started before a policy change.
  Future<Result<StanzaError, DiscoInfo>> discoInfoQuery(
    JID entity, {
    String? node,
    bool shouldEncrypt = false,
    bool shouldCache = true,
  }) async {
    final tracker = _discoInfoTracker;
    Future<Result<StanzaError, DiscoInfo>> request() =>
        _query(() => _requestDiscoInfo(entity, node, shouldEncrypt));
    if (!shouldCache) {
      final result = await request();
      return tracker == _discoInfoTracker
          ? result
          : Result(UnknownDiscoError());
    }
    DiscoInfo? info;
    final cacheKey = DiscoCacheKey(entity, node);
    final ecm = getAttributes().getManagerById<EntityCapabilitiesManager>(
      entityCapabilitiesManager,
    );
    final ffuture = await _cacheLock
        .synchronized<Future<Future<Result<StanzaError, DiscoInfo>>?>?>(
          () async {
            // Check if we already know what the JID supports
            if (_discoInfoCache.containsKey(cacheKey)) {
              info = _discoInfoCache[cacheKey];
              return null;
            } else {
              // Check if we know entity capabilities
              if (ecm != null && node == null) {
                info = await ecm.getCachedDiscoInfoFromJid(entity);
                if (info != null) {
                  return null;
                }
              }

              if (tracker != _discoInfoTracker) return null;
              return tracker.waitFor(cacheKey);
            }
          },
        );

    if (tracker != _discoInfoTracker) return Result(UnknownDiscoError());
    if (info != null) {
      return Result<DiscoError, DiscoInfo>(info);
    } else {
      final future = await ffuture;
      if (future != null) {
        return future;
      }
    }

    final result = await request();
    if (tracker != _discoInfoTracker) return Result(UnknownDiscoError());
    if (result.isType<DiscoInfo>()) {
      _discoInfoCache[cacheKey] = result.get<DiscoInfo>();
    }
    await tracker.resolve(cacheKey, result);
    return result;
  }

  Future<Result<StanzaError, DiscoInfo>> _requestDiscoInfo(
    JID entity,
    String? node,
    bool shouldEncrypt,
  ) async {
    final stanza = await getAttributes().sendStanza(
      StanzaDetails(
        buildDiscoInfoQueryStanza(entity, node),
        shouldEncrypt: shouldEncrypt,
      ),
    );

    // Error handling
    if (stanza?.attributes['type'] == 'error') {
      return Result<StanzaError, DiscoInfo>(StanzaError.fromXMLNode(stanza!));
    }

    final query = stanza?.firstTag('query', xmlns: discoInfoXmlns);
    if (query == null) {
      return Result<DiscoError, DiscoInfo>(InvalidResponseDiscoError());
    }

    return Result<DiscoError, DiscoInfo>(DiscoInfo.fromQuery(query, entity));
  }

  /// Sends a disco items query to the (full) jid [entity], optionally with node=[node].
  Future<Result<StanzaError, List<DiscoItem>>> discoItemsQuery(
    JID entity, {
    String? node,
    bool shouldEncrypt = false,
  }) async {
    final key = DiscoCacheKey(entity, node);
    final tracker = _discoItemsTracker;
    final future = await tracker.waitFor(key);
    if (future != null) return future;
    if (tracker != _discoItemsTracker) return Result(UnknownDiscoError());
    final result = await _query<List<DiscoItem>>(() async {
      final stanza = await getAttributes().sendStanza(
        StanzaDetails(
          buildDiscoItemsQueryStanza(entity, node: node),
          shouldEncrypt: shouldEncrypt,
        ),
      );
      if (stanza?.attributes['type'] == 'error') {
        return Result(StanzaError.fromXMLNode(stanza!));
      }
      final query = stanza?.firstTag('query', xmlns: discoItemsXmlns);
      if (query == null) return Result(InvalidResponseDiscoError());

      final items = query
          .findTags('item')
          .map(
            (node) => DiscoItem(
              jid: JID.fromString(node.attributes['jid']! as String),
              node: node.attributes['node'] as String?,
              name: node.attributes['name'] as String?,
            ),
          )
          .toList();

      return Result(items);
    });
    if (tracker != _discoItemsTracker) return Result(UnknownDiscoError());
    await tracker.resolve(key, result);
    return result;
  }

  /// Reuse a complete service list until a new stream or explicit sweep.
  Future<Result<DiscoError, List<DiscoInfo>>> ensureDiscoSweep() async {
    if (_complete) return Result(_serverItems.values.toList());
    return performDiscoSweep();
  }

  /// Upload, room creation and channel search share a running discovery.
  Future<Result<DiscoError, List<DiscoInfo>>> performDiscoSweep() {
    _complete = false;
    final stream = _discoInfoTracker;
    return _sweep ??= _discover(() => stream == _discoInfoTracker).whenComplete(
      () {
        if (stream == _discoInfoTracker) _sweep = null;
      },
    );
  }

  Future<Result<DiscoError, List<DiscoInfo>>> _discover(
    bool Function() current,
  ) async {
    final attrs = getAttributes();
    final serverJid = attrs.getConnectionSettings().jid.toDomain();
    final result = await discoInfoQuery(serverJid);
    if (!current() || !result.isType<DiscoInfo>()) {
      return Result(UnknownDiscoError());
    }
    final server = result.get<DiscoInfo>();
    final discovered = <JID, DiscoInfo>{serverJid: server};
    _serverItems[serverJid] = server;
    attrs.sendEvent(ServerItemDiscoEvent(server));
    attrs.sendEvent(ServerDiscoDoneEvent());

    final response = await discoItemsQuery(serverJid);
    if (!current() || !response.isType<List<DiscoItem>>()) {
      return Result(UnknownDiscoError());
    }
    final visited = <JID>{serverJid};
    for (final item in response.get<List<DiscoItem>>()) {
      if (!visited.add(item.jid)) continue;
      final child = await discoInfoQuery(item.jid);
      if (!current()) return Result(UnknownDiscoError());
      if (child.isType<DiscoInfo>()) {
        final info = child.get<DiscoInfo>();
        discovered[item.jid] = info;
        _serverItems[item.jid] = info;
        attrs.sendEvent(ServerItemDiscoEvent(info));
      } else if (_serverItems[item.jid] case final cached?) {
        discovered[item.jid] = cached;
      }
    }
    _serverItems
      ..clear()
      ..addAll(discovered);
    _complete = discovered.length == visited.length;
    // Keep positive matches available, but do not report missing services
    // as definitively absent when one of the queries failed.
    if (!_complete) return Result(UnknownDiscoError());
    return Result(discovered.values.toList());
  }

  /// A wrapper function around discoInfoQuery: Returns true if the entity with JID
  /// [entity] supports the disco feature [feature]. If not, returns false.
  Future<bool> supportsFeature(JID entity, String feature) async {
    final info = await discoInfoQuery(entity);
    if (info.isType<StanzaError>()) return false;

    return info.get<DiscoInfo>().features.contains(feature);
  }
}
