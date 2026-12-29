import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';

class _FailOnceStore extends TestingRosterStateManager {
  _FailOnceStore() : super('old', []);
  bool fail = true;

  @override
  Future<void> commitRoster(
    String? version,
    List<String> removed,
    List<XmppRosterItem> modified,
    List<XmppRosterItem> added,
  ) async {
    if (fail) {
      fail = false;
      throw StateError('write failed');
    }
  }
}

void main() {
  test('a failed push can be retried without advancing the cache', () async {
    final events = <XmppEvent>[];
    final store = _FailOnceStore()..register(events.add);
    const item = XmppRosterItem(jid: 'user@example.org', subscription: 'to');
    final push = RosterPushResult(item, 'new');

    await expectLater(store.handleRosterPush(push), throwsStateError);
    expect(await store.getRosterVersion(), 'old');
    expect(store.getRosterItems(), isEmpty);
    expect(events, isEmpty);

    await store.handleRosterPush(push);
    expect(await store.getRosterVersion(), 'new');
    expect(store.getRosterItems(), [item]);
    expect(events, hasLength(1));
  });

  test('Test receiving a roster push', () async {
    final rs = TestingRosterStateManager(null, [])..register((_) {});

    await rs.handleRosterPush(
      RosterPushResult(
        const XmppRosterItem(
          jid: 'testuser@server.example',
          subscription: 'both',
        ),
        null,
      ),
    );

    expect(
      rs.getRosterItems().indexWhere(
            (item) => item.jid == 'testuser@server.example',
          ) !=
          -1,
      true,
    );
    expect(rs.loadCount, 1);
    expect(rs.getRosterItems().length, 1);

    // Receive another roster push
    await rs.handleRosterPush(
      RosterPushResult(
        const XmppRosterItem(
          jid: 'testuser2@server2.example',
          subscription: 'to',
        ),
        null,
      ),
    );

    expect(
      rs.getRosterItems().indexWhere(
            (item) => item.jid == 'testuser2@server2.example',
          ) !=
          -1,
      true,
    );
    expect(rs.loadCount, 1);
    expect(rs.getRosterItems().length, 2);

    // Remove one of the items
    await rs.handleRosterPush(
      RosterPushResult(
        const XmppRosterItem(
          jid: 'testuser2@server2.example',
          subscription: 'remove',
        ),
        null,
      ),
    );

    expect(rs.getRosterItems().single.jid, 'testuser@server.example');
    expect(rs.loadCount, 1);
    expect(rs.getRosterItems().length, 1);
  });

  test('Test a roster fetch', () async {
    final rs = TestingRosterStateManager(null, [])..register((_) {});

    // Fetch the roster
    await rs.handleRosterFetch(
      RosterRequestResult([
        const XmppRosterItem(
          jid: 'testuser@server.example',
          subscription: 'both',
        ),
        const XmppRosterItem(
          jid: 'testuser2@server2.example',
          subscription: 'to',
        ),
        const XmppRosterItem(
          jid: 'testuser3@server3.example',
          subscription: 'from',
        ),
      ], 'aaaaaaaa'),
    );

    expect(rs.loadCount, 1);
    expect(rs.getRosterItems().length, 3);
    expect(
      rs.getRosterItems().indexWhere(
            (item) => item.jid == 'testuser@server.example',
          ) !=
          -1,
      true,
    );
    expect(
      rs.getRosterItems().indexWhere(
            (item) => item.jid == 'testuser2@server2.example',
          ) !=
          -1,
      true,
    );
    expect(
      rs.getRosterItems().indexWhere(
            (item) => item.jid == 'testuser3@server3.example',
          ) !=
          -1,
      true,
    );
  });

  test('Test a roster fetch if we already have a roster', () async {
    XmppEvent? event;
    final rs =
        TestingRosterStateManager('aaaaa', [
          const XmppRosterItem(
            jid: 'testuser@server.example',
            subscription: 'both',
          ),
          const XmppRosterItem(
            jid: 'testuser2@server2.example',
            subscription: 'to',
          ),
          const XmppRosterItem(
            jid: 'testuser3@server3.example',
            subscription: 'from',
          ),
        ])..register((e) {
          event = e;
        });

    // Fetch the roster
    await rs.handleRosterFetch(
      RosterRequestResult([
        const XmppRosterItem(
          jid: 'testuser@server.example',
          subscription: 'both',
        ),
        const XmppRosterItem(
          jid: 'testuser2@server2.example',
          subscription: 'to',
        ),
        const XmppRosterItem(
          jid: 'testuser3@server3.example',
          subscription: 'both',
        ),
        const XmppRosterItem(
          jid: 'testuser4@server4.example',
          subscription: 'both',
        ),
      ], 'bbbbb'),
    );

    expect(event is RosterUpdatedEvent, true);
    final updateEvent = event! as RosterUpdatedEvent;

    expect(updateEvent.added.length, 1);
    expect(updateEvent.added.first.jid, 'testuser4@server4.example');
    expect(updateEvent.modified.length, 1);
    expect(updateEvent.modified.first.jid, 'testuser3@server3.example');
    expect(updateEvent.removed.isEmpty, true);
  });
}
