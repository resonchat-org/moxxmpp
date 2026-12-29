import 'package:meta/meta.dart';
import 'package:synchronized/synchronized.dart';

import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/roster/roster.dart';

class RosterCacheLoadResult {
  const RosterCacheLoadResult(this.version, this.roster);
  final String? version;
  final List<XmppRosterItem> roster;
}

/// This class manages the roster state in order to correctly process and persist
/// roster pushes and facilitate roster versioning requests.
abstract class BaseRosterStateManager {
  /// Indexed by bare JID. A null map has not yet been loaded.
  Map<String, XmppRosterItem>? _currentRoster;

  /// The cached version of the roster version.
  String? _currentVersion;

  /// A critical section locking both _currentRoster and _currentVersion.
  final Lock _lock = Lock();

  /// A function to send an XmppEvent to moxxmpp's main event bus
  late void Function(XmppEvent) _sendEvent;

  /// Overrideable function
  /// Loads the old cached version of the roster and optionally that roster version
  /// from persistent storage into a RosterCacheLoadResult object.
  Future<RosterCacheLoadResult> loadRosterCache();

  /// Overrideable function
  /// Commits the roster data to persistent storage.
  ///
  /// [version] is the roster version string. If none was provided, then this value
  /// is null.
  ///
  /// [removed] is a (possibly empty) list of bare JIDs that are removed from the
  /// roster.
  ///
  /// [modified] is a (possibly empty) list of XmppRosterItems that are modified. Correlation with
  /// the cache is done using its jid attribute.
  ///
  /// [added] is a (possibly empty) list of XmppRosterItems that are added by the
  /// roster push or roster fetch request.
  Future<void> commitRoster(
    String? version,
    List<String> removed,
    List<XmppRosterItem> modified,
    List<XmppRosterItem> added,
  );

  /// Internal function. Registers functions from the RosterManger against this
  /// instance.
  void register(void Function(XmppEvent) sendEvent) {
    _sendEvent = sendEvent;
  }

  /// Load and cache or return the cached roster version.
  Future<String?> getRosterVersion() async {
    return _lock.synchronized(() async {
      await _loadRosterCache();

      return _currentVersion;
    });
  }

  Future<void> _loadRosterCache() async {
    if (_currentRoster != null) return;
    final result = await loadRosterCache();
    _currentRoster = {for (final item in result.roster) item.jid: item};
    _currentVersion = result.version;
  }

  Future<void> handleRosterPush(RosterPushResult event) =>
      _apply([event.item], event.ver, complete: false);

  /// A roster query is a full snapshot. A versioned IQ with no query never
  /// reaches this method, and leaves the cache untouched.
  Future<void> handleRosterFetch(RosterRequestResult result) =>
      _apply(result.items, result.ver, complete: true);

  Future<void> _apply(
    List<XmppRosterItem> items,
    String? version, {
    required bool complete,
  }) => _lock.synchronized(() async {
    await _loadRosterCache();
    final current = _currentRoster!;
    final removed = <String>{};
    final modified = <XmppRosterItem>[];
    final added = <XmppRosterItem>[];
    if (complete) {
      removed.addAll(current.keys);
    }
    for (final item in items) {
      if (item.subscription == 'remove') {
        removed.add(item.jid);
        continue;
      }
      removed.remove(item.jid);
      final old = current[item.jid];
      if (old == null) {
        added.add(item);
      } else if (old != item) {
        modified.add(item);
      }
    }
    final changed =
        removed.isNotEmpty || modified.isNotEmpty || added.isNotEmpty;
    if (!complete && !changed && version == _currentVersion) return;
    final deletions = removed.toList();
    // A failed write must leave the previous version available for retry.
    await commitRoster(version, deletions, modified, added);
    for (final jid in deletions) {
      current.remove(jid);
    }
    for (final item in modified.followedBy(added)) {
      current[item.jid] = item;
    }
    _currentVersion = version;
    if (changed || complete) {
      _sendEvent(RosterUpdatedEvent(deletions, modified, added));
    }
  });

  @visibleForTesting
  List<XmppRosterItem> getRosterItems() => _currentRoster!.values.toList();
}

@visibleForTesting
class TestingRosterStateManager extends BaseRosterStateManager {
  TestingRosterStateManager(this.initialRosterVersion, this.initialRoster);
  final String? initialRosterVersion;
  final List<XmppRosterItem> initialRoster;
  int loadCount = 0;

  @override
  Future<RosterCacheLoadResult> loadRosterCache() async {
    loadCount++;
    return RosterCacheLoadResult(initialRosterVersion, initialRoster);
  }

  @override
  Future<void> commitRoster(
    String? version,
    List<String> removed,
    List<XmppRosterItem> modified,
    List<XmppRosterItem> added,
  ) async {}
}
