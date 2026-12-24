import 'package:meta/meta.dart';

import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';

/// Marks a delayed stanza even when its optional sender is absent.
class DelayedMessage implements StanzaHandlerExtension {
  const DelayedMessage([this.timestamp]);

  /// Earliest valid delay for display, including delays without a sender.
  final DateTime? timestamp;
}

@immutable
class DelayedDeliveryData implements StanzaHandlerExtension {
  const DelayedDeliveryData(this.from, this.timestamp);

  /// The timestamp the message was originally sent.
  final DateTime timestamp;

  /// The JID that originally sent the message.
  final JID from;
}

class DelayedDeliveryManager extends XmppManagerBase {
  DelayedDeliveryManager() : super(delayedDeliveryManager);

  @override
  Future<bool> isSupported() async => true;

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      tagName: 'delay',
      tagXmlns: delayedDeliveryXmlns,
      callback: _onIncomingMessage,
      priority: delayedDeliveryPriority,
    ),
  ];

  Future<StanzaHandlerData> _onIncomingMessage(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    DateTime? earliest;
    final delays = stanza.findTags('delay', xmlns: delayedDeliveryXmlns);
    for (final delay in delays) {
      final stamp = DateTime.tryParse(
        delay.attributes['stamp'] as String? ?? '',
      );
      if (stamp == null) continue;
      if (earliest == null || stamp.isBefore(earliest)) earliest = stamp;
      // Preserve the first tag's attribution independently of display time.
      if (!identical(delay, delays.first)) continue;
      final from = delay.attributes['from'] as String?;
      if (from != null && from.isNotEmpty) {
        state.extensions.set(DelayedDeliveryData(JID.fromString(from), stamp));
      }
    }
    state.extensions.set(DelayedMessage(earliest));
    return state;
  }
}
