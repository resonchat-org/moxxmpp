import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'helpers/logging.dart';
import 'helpers/manager.dart';
import 'helpers/xmpp.dart';

void main() {
  initLogger();
  test(
    'a full snapshot replaces missing items and preserves groups on push',
    () async {
      const gone = XmppRosterItem(
        jid: 'gone@example.org',
        subscription: 'both',
      );
      final state = TestingRosterStateManager('old', [gone]);
      final manager = RosterManager(state);
      final holder = TestingManagerHolder(
        sendStanza: (details) async => XMLNode.fromString(
          '<iq type="result"><query xmlns="jabber:iq:roster" ver="v2"><item jid="bob@example.org"><group>Work</group></item></query></iq>',
        ),
      );
      await holder.register([manager]);
      await manager.requestRoster();
      expect(state.getRosterItems().single.groups, ['Work']);
      expect(state.getRosterItems().single.subscription, 'none');
      expect((holder.sentEvents.single as RosterUpdatedEvent).removed, [
        gone.jid,
      ]);
      final push = Stanza.iq(
        type: 'set',
        id: '1',
        children: [
          XMLNode.fromString(
            '<query xmlns="jabber:iq:roster" ver="v3"><item jid="bob@example.org" subscription="both"><group>Family</group><group>Work</group></item></query>',
          ),
        ],
      );
      await manager.getIncomingStanzaHandlers().single.callback(
        push,
        StanzaHandlerData(false, false, push, TypedMap()),
      );
      expect(state.getRosterItems().single.groups, ['Family', 'Work']);
      expect(await state.getRosterVersion(), 'v3');
      final late = Stanza.iq(
        type: 'result',
        children: [
          XMLNode.fromString(
            '<query xmlns="jabber:iq:roster" ver="stale"><item jid="bob@example.org" subscription="remove"/></query>',
          ),
        ],
      );
      await manager.getIncomingStanzaHandlers().single.callback(
        late,
        StanzaHandlerData(false, false, late, TypedMap()),
      );
      expect(await state.getRosterVersion(), 'v3');
      expect(state.getRosterItems().single.groups, ['Family', 'Work']);
    },
  );

  test('only a valid complete query can empty a cached roster', () async {
    const item = XmppRosterItem(jid: 'bob@example.org', subscription: 'both');
    final state = TestingRosterStateManager('old', [item]);
    final manager = RosterManager(state);
    var result = '<iq type="result"/>';
    final holder = TestingManagerHolder(
      sendStanza: (_) async => XMLNode.fromString(result),
    );
    await holder.register([manager]);
    expect(
      (await manager.requestRoster(
        useRosterVersion: false,
      )).isType<NoQueryError>(),
      isTrue,
    );
    expect(state.getRosterItems(), [item]);
    result =
        '<iq type="result"><query xmlns="jabber:iq:roster"><item/></query></iq>';
    expect((await manager.requestRoster()).isType<UnknownError>(), isTrue);
    expect(state.getRosterItems(), [item]);
    result = '<iq type="result"><query xmlns="jabber:iq:roster"/></iq>';
    await manager.requestRoster();
    expect(state.getRosterItems(), isEmpty);
    expect(await state.getRosterVersion(), isNull);
  });

  test('Test a versioned roster fetch returning an empty iq', () async {
    final sm = TestingRosterStateManager('ver14', []);
    final rm = RosterManager(sm);
    final cs = ConnectionSettings(
      jid: JID.fromString('user@example.org'),
      password: 'abc123',
    );
    final socket = StubTCPSocket([
      ...buildAuthenticatedPlay(cs),
      StanzaExpectation(
        '<iq xmlns="jabber:client" id="r1h3vzp7" type="get"><query xmlns="jabber:iq:roster" ver="ver14"/></iq>',
        '<iq xmlns="jabber:client" id="r1h3vzp7" type="result" />',
        ignoreId: true,
        adjustId: true,
      ),
    ]);
    final conn = XmppConnection(
      TestingReconnectionPolicy(),
      AlwaysConnectedConnectivityManager(),
      ClientToServerNegotiator(),
      socket,
    )..connectionSettings = cs;
    await conn.registerManagers([rm, PresenceManager()]);
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
      RosterFeatureNegotiator(),
    ]);

    // Connect
    await conn.connect(shouldReconnect: false, waitUntilLogin: true);

    // Request the roster
    final rawResult = await rm.requestRoster();
    expect(rawResult.isType<RosterRequestResult>(), true);
    final result = rawResult.get<RosterRequestResult>();
    expect(result.items.isEmpty, true);
  });
}
