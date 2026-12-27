import 'package:meta/meta.dart';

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
import 'package:moxxmpp/src/xeps/xep_0004.dart';
import 'package:moxxmpp/src/xeps/xep_0030/errors.dart';
import 'package:moxxmpp/src/xeps/xep_0030/types.dart';
import 'package:moxxmpp/src/xeps/xep_0030/xep_0030.dart';
import 'package:moxxmpp/src/xeps/xep_0060/errors.dart';
import 'package:moxxmpp/src/xeps/xep_0060/helpers.dart';

class PubSubPublishOptions {
  const PubSubPublishOptions({this.accessModel, this.maxItems});
  final String? accessModel;
  final String? maxItems;

  XMLNode toXml() {
    return DataForm(
      type: 'submit',
      instructions: [],
      reported: [],
      items: [],
      fields: [
        const DataFormField(
          options: [],
          isRequired: false,
          values: [pubsubPublishOptionsXmlns],
          varAttr: 'FORM_TYPE',
          type: 'hidden',
        ),
        if (accessModel != null)
          DataFormField(
            options: [],
            isRequired: false,
            values: [accessModel!],
            varAttr: 'pubsub#access_model',
          ),
        if (maxItems != null)
          DataFormField(
            options: [],
            isRequired: false,
            values: [maxItems!],
            varAttr: 'pubsub#max_items',
          ),
      ],
    ).toXml();
  }
}

class PubSubItem {
  const PubSubItem({
    required this.id,
    required this.node,
    required this.payload,
    this.publisher,
  });
  final String id;
  final String node;
  final XMLNode payload;

  /// The service-stamped item publisher (`pubsub#itempublisher`), when the
  /// node configuration enables it.
  final String? publisher;

  static PubSubItem? _parse(String node, XMLNode item) {
    final id = item.attributes['id'];
    if (id is! String || id.isEmpty || item.children.isEmpty) return null;
    final publisher = item.attributes['publisher'];
    return PubSubItem(
      id: id,
      node: node,
      payload: item.children.first,
      publisher: publisher is String && publisher.isNotEmpty ? publisher : null,
    );
  }

  @override
  String toString() => '$id: ${payload.toXml()}';
}

class PubSubManager extends XmppManagerBase {
  PubSubManager() : super(pubsubManager);

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      tagName: 'event',
      tagXmlns: pubsubEventXmlns,
      callback: _onPubsubMessage,
    ),
  ];

  @override
  Future<bool> isSupported() async => true;

  Future<StanzaHandlerData> _onPubsubMessage(
    Stanza message,
    StanzaHandlerData state,
  ) async {
    logger.finest('Received PubSub event');
    final event = message.firstTag('event', xmlns: pubsubEventXmlns)!;
    final from = message.attributes['from'];
    if (from is! String || from.isEmpty) return state..done = true;

    // Node deleted / purged — no items payload.
    final delete = event.firstTag('delete');
    if (delete?.attributes['node'] case final String node) {
      getAttributes().sendEvent(PubSubNodeDeletedEvent(node: node, from: from));
      return state..done = true;
    }
    final purge = event.firstTag('purge');
    if (purge?.attributes['node'] case final String node) {
      getAttributes().sendEvent(PubSubNodePurgedEvent(node: node, from: from));
      return state..done = true;
    }

    final items = event.firstTag('items');
    if (items == null) return state..done = true;
    final node = items.attributes['node'];
    if (node is! String) return state..done = true;

    // XEP-0060 retract notifications (used by XEP-0402 bookmark removal).
    for (final retract in items.findTags('retract')) {
      final id = retract.attributes['id'] as String?;
      if (id == null) continue;
      getAttributes().sendEvent(
        PubSubRetractEvent(node: node, id: id, from: from),
      );
    }

    for (final item in items.findTags('item')) {
      final parsed = PubSubItem._parse(node, item);
      if (parsed == null) {
        final id = item.attributes['id'];
        if (id is String && id.isNotEmpty && item.children.isEmpty) {
          getAttributes().sendEvent(
            PubSubAnnouncementEvent(node: node, id: id, from: from),
          );
        }
        continue;
      }
      getAttributes().sendEvent(
        PubSubNotificationEvent(item: parsed, from: from),
      );
    }

    return state..done = true;
  }

  Future<int> _getNodeItemCount(JID jid, String node) async {
    final dm = getAttributes().getManagerById<DiscoManager>(discoManager)!;
    final response = await dm.discoItemsQuery(jid, node: node);
    var count = 0;
    if (response.isType<DiscoError>()) {
      logger.warning(
        '_getNodeItemCount: disco#items query failed. Assuming no items.',
      );
    } else {
      count = response.get<List<DiscoItem>>().length;
    }

    return count;
  }

  // TODO(PapaTutuWawa): This should return a Result<T> in case we cannot proceed
  //                     with the requested configuration.
  @visibleForTesting
  Future<PubSubPublishOptions> preprocessPublishOptions(
    JID jid,
    String node,
    PubSubPublishOptions options,
  ) async {
    if (options.maxItems != null) {
      final dm = getAttributes().getManagerById<DiscoManager>(discoManager)!;
      final result = await dm.discoInfoQuery(jid);
      if (result.isType<DiscoError>()) {
        if (options.maxItems == 'max') {
          logger.severe(
            'disco#info query failed and options.maxItems is set to "max".',
          );
          return options;
        }
      }

      final nodeMultiItemsSupported =
          result.isType<DiscoInfo>() &&
          result.get<DiscoInfo>().features.contains(pubsubNodeConfigMultiItems);
      final nodeMaxSupported =
          result.isType<DiscoInfo>() &&
          result.get<DiscoInfo>().features.contains(pubsubNodeConfigMax);
      if (options.maxItems != null && !nodeMultiItemsSupported) {
        // TODO(PapaTutuWawa): Here, we need to admit defeat
        logger.finest('PubSub host does not support multi-items!');

        return PubSubPublishOptions(accessModel: options.accessModel);
      } else if (options.maxItems == 'max' && !nodeMaxSupported) {
        logger.finest(
          'PubSub host does not support node-config-max. Working around it',
        );
        final count = await _getNodeItemCount(jid, node) + 1;

        return PubSubPublishOptions(
          accessModel: options.accessModel,
          maxItems: '$count',
        );
      }
    }

    return options;
  }

  Future<Result<PubSubError, bool>> subscribe(JID jid, String node) async {
    final attrs = getAttributes();
    final result = (await attrs.sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'set',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubXmlns,
              children: [
                XMLNode(
                  tag: 'subscribe',
                  attributes: <String, String>{
                    'node': node,
                    'jid': attrs.getFullJID().toBare().toString(),
                  },
                ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    ))!;

    if (result.attributes['type'] != 'result') {
      return Result(UnknownPubSubError());
    }

    final pubsub = result.firstTag('pubsub', xmlns: pubsubXmlns);
    if (pubsub == null) {
      return Result(UnknownPubSubError());
    }

    final subscription = pubsub.firstTag('subscription');
    if (subscription == null) {
      return Result(UnknownPubSubError());
    }

    return Result(subscription.attributes['subscription'] == 'subscribed');
  }

  Future<Result<PubSubError, bool>> unsubscribe(JID jid, String node) async {
    final attrs = getAttributes();
    final result = (await attrs.sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'set',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubXmlns,
              children: [
                XMLNode(
                  tag: 'unsubscribe',
                  attributes: <String, String>{
                    'node': node,
                    'jid': attrs.getFullJID().toBare().toString(),
                  },
                ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    ))!;

    if (result.attributes['type'] != 'result') {
      return Result(UnknownPubSubError());
    }

    final pubsub = result.firstTag('pubsub', xmlns: pubsubXmlns);
    if (pubsub == null) {
      return Result(UnknownPubSubError());
    }

    final subscription = pubsub.firstTag('subscription');
    if (subscription == null) {
      return Result(UnknownPubSubError());
    }

    return Result(subscription.attributes['subscription'] == 'none');
  }

  /// Publish [payload] to the PubSub node [node] on JID [jid]. Returns true if it
  /// was successful. False otherwise.
  Future<Result<PubSubError, bool>> publish(
    JID jid,
    String node,
    XMLNode payload, {
    String? id,
    PubSubPublishOptions? options,
  }) async {
    return _publish(jid, node, payload, id: id, options: options);
  }

  Future<Result<PubSubError, bool>> _publish(
    JID jid,
    String node,
    XMLNode payload, {
    String? id,
    PubSubPublishOptions? options,
    // Should, if publishing fails, try to reconfigure and publish again?
    bool tryConfigureAndPublish = true,
  }) async {
    PubSubPublishOptions? pubOptions;
    if (options != null) {
      pubOptions = await preprocessPublishOptions(jid, node, options);
    }

    final result = (await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'set',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubXmlns,
              children: [
                XMLNode(
                  tag: 'publish',
                  attributes: <String, String>{'node': node},
                  children: [
                    XMLNode(
                      tag: 'item',
                      attributes: {if (id != null) 'id': id},
                      children: [payload],
                    ),
                  ],
                ),
                if (pubOptions != null)
                  XMLNode(
                    tag: 'publish-options',
                    children: [pubOptions.toXml()],
                  ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    ))!;
    if (result.attributes['type'] != 'result') {
      final error = getPubSubError(result);

      // If preconditions are not met, configure the node
      if (error is PreconditionsNotMetError && tryConfigureAndPublish) {
        final configureResult = await configure(jid, node, pubOptions!);
        if (configureResult.isType<PubSubError>()) {
          return Result(configureResult.get<PubSubError>());
        }

        final publishResult = await _publish(
          jid,
          node,
          payload,
          id: id,
          options: options,
          tryConfigureAndPublish: false,
        );
        if (publishResult.isType<PubSubError>()) {
          return publishResult;
        }
      } else if (error is EjabberdMaxItemsError &&
          tryConfigureAndPublish &&
          options != null) {
        // TODO(Unknown): Remove once ejabberd fixes the bug. See errors.dart for more info.
        logger.warning(
          'Publish failed due to the server rejecting the usage of "max" for "max_items" in publish options. Configuring...',
        );
        final count = await _getNodeItemCount(jid, node) + 1;
        return publish(
          jid,
          node,
          payload,
          id: id,
          options: PubSubPublishOptions(
            accessModel: options.accessModel,
            maxItems: '$count',
          ),
        );
      } else {
        return Result(error);
      }
    }

    final pubsubElement = result.firstTag('pubsub', xmlns: pubsubXmlns);
    if (pubsubElement == null) {
      return Result(MalformedResponseError());
    }

    final publishElement = pubsubElement.firstTag('publish');
    if (publishElement == null) {
      return Result(MalformedResponseError());
    }

    final item = publishElement.firstTag('item');
    if (item == null) {
      return Result(MalformedResponseError());
    }

    if (id != null) {
      return Result(item.attributes['id'] == id);
    }

    return const Result(true);
  }

  Future<Result<PubSubError, List<PubSubItem>>> getItems(
    JID jid,
    String node, {
    int? maxItems,
  }) => _requestItems(jid, node, maxItems: maxItems);

  Future<Result<PubSubError, PubSubItem>> getItem(
    JID jid,
    String node,
    String id,
  ) async {
    final result = await _requestItems(jid, node, id: id);
    if (result.isType<PubSubError>()) return Result(result.get<PubSubError>());
    final items = result.get<List<PubSubItem>>();
    if (items.isEmpty) return Result(NoItemReturnedError());
    if (items.length != 1 || items.single.id != id) {
      return Result(MalformedResponseError());
    }
    return Result(items.single);
  }

  // A malformed snapshot must not look like an empty or partially deleted node.
  Future<Result<PubSubError, List<PubSubItem>>> _requestItems(
    JID jid,
    String node, {
    int? maxItems,
    String? id,
  }) async {
    final result = await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'get',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubXmlns,
              children: [
                XMLNode(
                  tag: 'items',
                  attributes: {
                    'node': node,
                    if (maxItems != null) 'max_items': maxItems.toString(),
                  },
                  children: [
                    if (id != null)
                      XMLNode(tag: 'item', attributes: {'id': id}),
                  ],
                ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    );
    if (result == null) return Result(MalformedResponseError());
    if (result.attributes['type'] != 'result') {
      return Result(getPubSubError(result));
    }
    final items = result
        .firstTag('pubsub', xmlns: pubsubXmlns)
        ?.firstTag('items');
    if (items == null || items.attributes['node'] != node) {
      return Result(MalformedResponseError());
    }
    final parsed = <PubSubItem>[];
    for (final child in items.children) {
      if (child.tag != 'item') return Result(MalformedResponseError());
      final item = PubSubItem._parse(node, child);
      if (item == null) return Result(MalformedResponseError());
      parsed.add(item);
    }
    return Result(parsed);
  }

  Future<Result<PubSubError, bool>> configure(
    JID jid,
    String node,
    PubSubPublishOptions options,
  ) async {
    final attrs = getAttributes();

    // Request the form
    final form = (await attrs.sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'get',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubOwnerXmlns,
              children: [
                XMLNode(
                  tag: 'configure',
                  attributes: <String, String>{'node': node},
                ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    ))!;
    if (form.attributes['type'] != 'result') {
      return Result(getPubSubError(form));
    }

    // Submit the *server's own* configuration form, with only the fields we
    // care about changed. Two things make the hand-built form that used to be
    // sent here wrong:
    //
    //  - FORM_TYPE. A node configuration is `pubsub#node_config`;
    //    `PubSubPublishOptions.toXml()` writes `pubsub#publish-options`,
    //    because that is the form a *publish* carries. Servers reject a
    //    `pubsub#owner#configure` whose FORM_TYPE is the publish-options one,
    //    so the reconfiguration silently did nothing and the node kept the
    //    access model it was created with.
    //  - Completeness. A `configure` submission replaces the whole
    //    configuration. Sending only `access_model` / `max_items` resets every
    //    other field to its default, which is why this has to start from the
    //    form the server just gave us rather than from scratch.
    //
    // This is what Conversations' `pushNodeConfiguration` does, and the failure
    // it prevents is a node that is readable by its owner but not by anyone
    // else — our own probes read our bundles and report them present while a
    // real peer cannot fetch them at all.
    // The `x` is not a child of the IQ: the response nests it as
    // `iq > pubsub > configure > x`, and `firstTag` only looks at direct
    // children, so it has to be walked down to.
    final x = form
        .firstTag('pubsub', xmlns: pubsubOwnerXmlns)
        ?.firstTag('configure')
        ?.firstTag('x', xmlns: dataFormsXmlns);
    if (x == null) {
      return Result(UnknownPubSubError());
    }
    x.attributes['type'] = 'submit';
    _setFormFieldValue(x, 'pubsub#access_model', options.accessModel);
    _setFormFieldValue(x, 'pubsub#max_items', options.maxItems);

    final submit = (await attrs.sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'set',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubOwnerXmlns,
              children: [
                XMLNode(
                  tag: 'configure',
                  attributes: <String, String>{'node': node},
                  children: [x],
                ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    ))!;
    if (submit.attributes['type'] != 'result') {
      return Result(getPubSubError(submit));
    }

    return const Result(true);
  }

  /// Sets the value of the field with `var` equal to [varAttr] in the data
  /// form [x], adding the field when the server did not include it.
  ///
  /// A field carries its value in one or more `<value/>` children; `type` and
  /// `var` live in attributes and must be preserved, so the field itself is
  /// edited in place rather than replaced. [value] being null means "do not
  /// touch this field", not "clear it".
  void _setFormFieldValue(XMLNode x, String varAttr, String? value) {
    if (value == null) return;

    for (final field in x.findTags('field')) {
      if (field.attributes['var'] != varAttr) continue;
      field.children.removeWhere((child) => child.tag == 'value');
      field.children.add(XMLNode(tag: 'value', text: value));
      return;
    }

    x.children.add(
      XMLNode(
        tag: 'field',
        attributes: <String, dynamic>{'var': varAttr},
        children: [XMLNode(tag: 'value', text: value)],
      ),
    );
  }

  /// Creates [node] on [jid] with the submitted configuration form [config]
  /// (an `x` data form of type submit). A `conflict` answer means the node
  /// already exists and is treated as success, matching XEP-0060 create usage.
  Future<Result<PubSubError, bool>> createNode(
    JID jid,
    String node,
    XMLNode config,
  ) async {
    final result = await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'set',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubXmlns,
              children: [
                XMLNode(tag: 'create', attributes: {'node': node}),
                XMLNode(tag: 'configure', children: [config]),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    );
    if (result == null) return Result(MalformedResponseError());
    if (result.attributes['type'] == 'result') return const Result(true);
    final error = result.firstTag('error');
    if (error?.firstTag('conflict') != null) return const Result(true);
    return Result(getPubSubError(result));
  }

  /// Fetches the owner configuration form for [node] on [jid].
  Future<Result<PubSubError, DataForm>> getNodeConfig(
    JID jid,
    String node,
  ) async {
    final form = await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'get',
          to: jid.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubOwnerXmlns,
              children: [
                XMLNode(tag: 'configure', attributes: {'node': node}),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    );
    if (form == null) return Result(MalformedResponseError());
    if (form.attributes['type'] != 'result') {
      return Result(getPubSubError(form));
    }
    final x = form
        .firstTag('pubsub', xmlns: pubsubOwnerXmlns)
        ?.firstTag('configure')
        ?.firstTag('x', xmlns: dataFormsXmlns);
    if (x == null) return Result(MalformedResponseError());
    try {
      return Result(parseDataForm(x));
    } catch (_) {
      return Result(MalformedResponseError());
    }
  }

  Future<Result<PubSubError, bool>> delete(JID host, String node) async {
    final request = (await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'set',
          to: host.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubOwnerXmlns,
              children: [
                XMLNode(
                  tag: 'delete',
                  attributes: <String, String>{'node': node},
                ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    ))!;

    if (request.attributes['type'] != 'result') {
      // TODO(Unknown): Be more specific
      return Result(UnknownPubSubError());
    }

    return const Result(true);
  }

  Future<Result<PubSubError, bool>> retract(
    JID host,
    String node,
    String itemId, {
    bool notify = false,
  }) async {
    final request = await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.iq(
          type: 'set',
          to: host.toString(),
          children: [
            XMLNode.xmlns(
              tag: 'pubsub',
              xmlns: pubsubXmlns,
              children: [
                XMLNode(
                  tag: 'retract',
                  attributes: <String, String>{
                    'node': node,
                    if (notify) 'notify': 'true',
                  },
                  children: [
                    XMLNode(
                      tag: 'item',
                      attributes: <String, String>{'id': itemId},
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
        shouldEncrypt: false,
      ),
    );
    if (request == null) return Result(MalformedResponseError());
    if (request.attributes['type'] != 'result') {
      return Result(getPubSubError(request));
    }

    return const Result(true);
  }
}
