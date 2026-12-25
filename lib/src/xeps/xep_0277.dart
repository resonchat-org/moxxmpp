// XEP-0277: Microblogging over PubSub.
//
// The wire model is an XEP-0060 item carrying an Atom 1.0 <entry>. Hashtags
// travel as Atom <category term='…'/> elements, attachments as enclosure
// links, the comments node as a rel='replies' link, and an optional related
// link. Parsing follows monocles chat / Movim: the publisher is authoritative,
// a different Atom author is rejected, and the Markdown source in a text
// content construct wins over the rendered XHTML body.

import 'package:uuid/uuid.dart';

import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/xeps/xep_0004.dart';
import 'package:moxxmpp/src/xeps/xep_0147.dart';

const String atomXmlns = 'http://www.w3.org/2005/Atom';
const String xhtmlXmlns = 'http://www.w3.org/1999/xhtml';

/// XEP-0277 personal microblog node on a user's PEP service.
const String microblogNode = 'urn:xmpp:microblog:0';

/// Prefix of the comments nodes created for individual posts.
const String microblogCommentsNodePrefix = '$microblogNode:comments/';

/// XEP-0472 social feed namespace, advertised alongside XEP-0277 by monocles.
const String pubsubSocialFeedNamespace = 'urn:xmpp:pubsub-social-feed:1';

/// Node configuration form type used by XEP-0060 node creation.
const String pubsubNodeConfigFormType =
    'http://jabber.org/protocol/pubsub#node_config';

/// Fallback publish/comments node item limit when a server rejects `max`.
const String microblogFallbackMaxItems = '1000';

/// The comments node belonging to [postId].
String microblogCommentsNode(String postId) =>
    '$microblogCommentsNodePrefix$postId';

/// A fresh item id for a post or comment. Item ids are publisher-chosen.
String newMicroblogItemId() => const Uuid().v4();

/// One parsed XEP-0277 post.
class MicroblogPost {
  const MicroblogPost({
    required this.id,
    required this.title,
    required this.content,
    required this.author,
    required this.published,
    required this.commentsNodeUri,
    required this.attachmentUrl,
    required this.attachmentType,
    required this.linkUrl,
  });

  final String id;
  final String title;
  final String content;

  /// Bare JID of the publisher, always normalised from the node owner.
  final String author;
  final DateTime published;
  final String? commentsNodeUri;
  final String? attachmentUrl;
  final String? attachmentType;
  final String? linkUrl;
}

/// One parsed comment or like (title `♥` on a comments node).
class MicroblogComment {
  const MicroblogComment({
    required this.id,
    required this.title,
    required this.author,
    required this.published,
  });

  final String id;
  final String title;
  final String? author;
  final DateTime? published;

  /// Likes are comments whose whole title is the heart marker.
  bool get isLike => title.trim() == '\u2665';
}

/// Parsed result of a comments-node listing.
class MicroblogDiscussion {
  const MicroblogDiscussion({required this.comments, required this.likes});

  final List<MicroblogComment> comments;
  final List<MicroblogComment> likes;

  static const empty = MicroblogDiscussion(
    comments: <MicroblogComment>[],
    likes: <MicroblogComment>[],
  );
}

/// Parses one microblog item payload (an Atom `<entry>`, or an `<item>`
/// wrapper containing one) published by [publisher].
MicroblogPost? parseMicroblogPost(
  XMLNode payload, {
  required String itemId,
  required String publisher,
  DateTime? fallbackTime,
}) {
  final owner = _bareJid(publisher);
  if (owner == null || itemId.trim().isEmpty) return null;
  final entry = _atomEntry(payload);
  if (entry == null) return null;

  final authorUri = entry
      .firstTag('author', xmlns: atomXmlns)
      ?.firstTag('uri', xmlns: atomXmlns)
      ?.innerText()
      .trim();
  if (authorUri != null && authorUri.toLowerCase().startsWith('xmpp:')) {
    final author = _authorJidFromUri(authorUri);
    if (author != null && !_sameJid(author, owner)) return null;
  }

  final title = atomTextToMarkdown(entry.firstTag('title', xmlns: atomXmlns));
  final content = atomTextToMarkdown(_preferredContent(entry));

  var published = _parseAtomDate(
    entry.firstTag('published', xmlns: atomXmlns)?.innerText(),
  );
  published ??= _parseAtomDate(
    entry.firstTag('updated', xmlns: atomXmlns)?.innerText(),
  );

  String? commentsNode;
  String? attachmentUrl;
  String? attachmentType;
  String? linkUrl;
  for (final child in entry.findTags('link', xmlns: atomXmlns)) {
    final rel = child.attributes['rel'];
    final href = child.attributes['href'];
    if (rel is! String || href is! String || href.trim().isEmpty) continue;
    final value = href.trim();
    switch (rel) {
      case 'replies':
        if (commentsNode == null || child.attributes['title'] == 'comments') {
          commentsNode = value;
        }
      case 'enclosure':
        if (attachmentUrl == null) {
          attachmentUrl = value;
          final type = child.attributes['type'];
          attachmentType = type is String && type.trim().isNotEmpty
              ? type.trim()
              : null;
        }
      case 'related':
        linkUrl ??= value;
    }
  }

  final withTags = _appendCategories(entry, title ?? '', content ?? '');
  return MicroblogPost(
    id: itemId,
    title: title ?? '',
    content: withTags ?? '',
    author: owner,
    published: published ?? (fallbackTime ?? DateTime.now()).toUtc(),
    commentsNodeUri: commentsNode,
    attachmentUrl: attachmentUrl,
    attachmentType: attachmentType,
    linkUrl: linkUrl,
  );
}

/// Parses one comments-node item. [stampedPublisher] is the pubsub service's
/// `publisher` item attribute when the server supports `itempublisher`.
MicroblogComment? parseMicroblogComment(
  XMLNode payload, {
  required String itemId,
  String? stampedPublisher,
}) {
  if (itemId.trim().isEmpty) return null;
  final entry = _atomEntry(payload);
  if (entry == null) return null;
  final title =
      atomTextToMarkdown(entry.firstTag('title', xmlns: atomXmlns)) ?? '';

  String? author;
  final authorUri = entry
      .firstTag('author', xmlns: atomXmlns)
      ?.firstTag('uri', xmlns: atomXmlns)
      ?.innerText()
      .trim();
  if (authorUri != null && authorUri.toLowerCase().startsWith('xmpp:')) {
    author = _authorJidFromUri(authorUri);
  }
  final stamped = stampedPublisher == null ? null : _bareJid(stampedPublisher);
  if (stamped != null) {
    if (author == null) {
      author = stamped;
    } else if (!_sameJid(author, stamped)) {
      return null;
    }
  }

  final published =
      _parseAtomDate(
        entry.firstTag('published', xmlns: atomXmlns)?.innerText(),
      ) ??
      _parseAtomDate(entry.firstTag('updated', xmlns: atomXmlns)?.innerText());
  return MicroblogComment(
    id: itemId,
    title: title,
    author: author,
    published: published,
  );
}

/// Parses the Atom entries from [pubsub] (an XEP-0060 `<pubsub>` payload)
/// authored by [publisher].
List<MicroblogPost> parseMicroblogItems(
  XMLNode pubsub, {
  required String publisher,
  DateTime? fallbackTime,
}) {
  final items = pubsub.firstTag('items');
  if (items == null) return const <MicroblogPost>[];
  final out = <MicroblogPost>[];
  for (final item in items.findTags('item')) {
    final id = item.attributes['id'];
    if (id is! String || id.isEmpty) continue;
    final payload = item.children.isNotEmpty ? item.children.first : item;
    final post = parseMicroblogPost(
      payload,
      itemId: id,
      publisher: publisher,
      fallbackTime: fallbackTime,
    );
    if (post != null) out.add(post);
  }
  return out;
}

/// A built XEP-0277 entry ready to be published as the payload of an item.
///
/// [updated] is required; [published] is the original publication time when
/// editing (defaults to [updated] for a new post).
XMLNode buildMicroblogEntry({
  required String postId,
  required String ownerJid,
  required DateTime updated,
  String? displayName,
  String title = '',
  String content = '',
  String? attachmentUrl,
  String? attachmentType,
  String? linkUrl,
  DateTime? published,
  String generator = 'ResonChat',
  String? generatorVersion,
  String? generatorUri,
}) {
  final owner = _bareJid(ownerJid) ?? ownerJid.trim();
  final ownerJidParsed = _tryJid(owner);
  final domain = ownerJidParsed?.domain ?? _domainPart(owner);
  final escapedOwner = _escapeXmppUriJid(owner);
  final publishedAt = (published ?? updated).toUtc();
  final updatedAt = updated.toUtc();
  final date = _atomDay(publishedAt);
  final commentsNode = microblogCommentsNode(postId);

  final entry = XMLNode(
    tag: 'entry',
    attributes: {'xmlns': atomXmlns},
    children: <XMLNode>[
      XMLNode(tag: 'id', text: 'tag:$domain,$date:$postId'),
      XMLNode(
        tag: 'link',
        attributes: {
          'rel': 'alternate',
          'href':
              'xmpp:$escapedOwner?;node=$microblogNode;item=${Uri.encodeComponent(postId)}',
        },
      ),
      XMLNode(
        tag: 'link',
        attributes: {
          'rel': 'replies',
          'title': 'comments',
          'href':
              'xmpp:$escapedOwner?;node=${Uri.encodeComponent(commentsNode)}',
        },
      ),
      XMLNode(tag: 'title', attributes: {'type': 'text'}, text: title),
    ],
  );
  if (content.isNotEmpty) {
    entry
      ..addChild(
        XMLNode(tag: 'content', attributes: {'type': 'text'}, text: content),
      )
      ..addChild(
        XMLNode(
          tag: 'content',
          attributes: {'type': 'xhtml'},
          children: [markdownToXhtmlDiv(content)],
        ),
      );
  }
  for (final tag in extractHashtags('$title\n$content')) {
    entry.addChild(XMLNode(tag: 'category', attributes: {'term': tag}));
  }
  final attachment = attachmentUrl?.trim();
  if (attachment != null && attachment.isNotEmpty) {
    entry.addChild(
      XMLNode(
        tag: 'link',
        attributes: {
          'rel': 'enclosure',
          'href': attachment,
          'type': (attachmentType == null || attachmentType.trim().isEmpty)
              ? 'application/octet-stream'
              : attachmentType.trim(),
        },
      ),
    );
  }
  final related = linkUrl?.trim();
  if (related != null && related.isNotEmpty) {
    entry.addChild(
      XMLNode(tag: 'link', attributes: {'rel': 'related', 'href': related}),
    );
  }
  final name = (displayName ?? '').trim().isEmpty ? owner : displayName!.trim();
  entry
    ..addChild(
      XMLNode(
        tag: 'author',
        children: [
          XMLNode(tag: 'name', text: name),
          XMLNode(tag: 'uri', text: 'xmpp:$escapedOwner'),
        ],
      ),
    )
    ..addChild(XMLNode(tag: 'published', text: _atomTimestamp(publishedAt)))
    ..addChild(XMLNode(tag: 'updated', text: _atomTimestamp(updatedAt)))
    ..addChild(
      XMLNode(
        tag: 'generator',
        attributes: {
          'uri': generatorUri ?? 'https://resonchat.org',
          if (generatorVersion != null) 'version': generatorVersion,
        },
        text: generator,
      ),
    );
  return entry;
}

/// A built comment entry (Atom text construct in `<title>`).
XMLNode buildMicroblogCommentEntry({
  required String commentId,
  required String ownerJid,
  required String text,
  required DateTime updated,
  String? displayName,
}) {
  final owner = _bareJid(ownerJid) ?? ownerJid.trim();
  final domain = _tryJid(owner)?.domain ?? _domainPart(owner);
  final escapedOwner = _escapeXmppUriJid(owner);
  final now = updated.toUtc();
  final date = _atomDay(now);
  final name = (displayName ?? '').trim().isEmpty ? owner : displayName!.trim();
  return XMLNode.xmlns(
    tag: 'entry',
    xmlns: atomXmlns,
    children: [
      XMLNode(tag: 'title', attributes: {'type': 'text'}, text: text),
      XMLNode(
        tag: 'author',
        children: [
          XMLNode(tag: 'name', text: name),
          XMLNode(tag: 'uri', text: 'xmpp:$escapedOwner'),
        ],
      ),
      XMLNode(tag: 'id', text: 'tag:$domain,$date:comments-$commentId'),
      XMLNode(tag: 'published', text: _atomTimestamp(now)),
      XMLNode(tag: 'updated', text: _atomTimestamp(now)),
    ],
  );
}

/// XEP-0060 node configuration for a personal microblog node.
XMLNode buildMicroblogNodeConfigXml({String maxItems = 'max'}) {
  const fields = <(String, String)>[
    ('pubsub#node_type', 'leaf'),
    ('pubsub#type', microblogNode),
    ('pubsub#access_model', 'presence'),
    ('pubsub#persist_items', '1'),
    ('pubsub#deliver_payloads', '0'),
    ('pubsub#send_last_published_item', 'never'),
    ('pubsub#notify_retract', '1'),
    ('pubsub#deliver_notifications', '1'),
    ('pubsub#publish_model', 'publishers'),
  ];
  return _nodeConfigForm(fields: [...fields, ('pubsub#max_items', maxItems)]);
}

/// XEP-0060 node configuration for a post's comments node.
XMLNode buildMicroblogCommentsNodeConfigXml({
  String maxItems = 'max',
  String accessModel = 'presence',
  List<String> rosterGroups = const <String>[],
  bool includeItemPublisher = true,
}) {
  final fields = <(String, String)>[
    ('pubsub#node_type', 'leaf'),
    ('pubsub#type', '$microblogNode:comments'),
    ('pubsub#persist_items', '1'),
    ('pubsub#notify_retract', '1'),
    ('pubsub#deliver_notifications', '1'),
    ('pubsub#deliver_payloads', '1'),
    ('pubsub#send_last_published_item', 'on_sub'),
    ('pubsub#publish_model', 'open'),
    ('pubsub#itemreply', 'publisher'),
    if (includeItemPublisher) ('pubsub#itempublisher', '1'),
  ];
  final form = _nodeConfigForm(
    fields: [
      ...fields,
      ('pubsub#access_model', accessModel),
      ('pubsub#max_items', maxItems),
    ],
  );
  if (rosterGroups.isNotEmpty) {
    form.addChild(
      XMLNode(
        tag: 'field',
        attributes: {'var': 'pubsub#roster_groups_allowed'},
        children: [
          for (final group in rosterGroups) XMLNode(tag: 'value', text: group),
        ],
      ),
    );
  }
  return form;
}

XMLNode _nodeConfigForm({required List<(String, String)> fields}) {
  final form = DataForm(
    type: 'submit',
    instructions: const <String>[],
    reported: const <DataFormField>[],
    items: const <List<DataFormField>>[],
    fields: [
      const DataFormField(
        options: <DataFormOption>[],
        isRequired: false,
        values: [pubsubNodeConfigFormType],
        varAttr: 'FORM_TYPE',
        type: 'hidden',
      ),
      for (final (name, value) in fields)
        DataFormField(
          options: const <DataFormOption>[],
          isRequired: false,
          values: [value],
          varAttr: name,
        ),
    ],
  );
  return form.toXml();
}

/// Parses an `xmpp:` URI pointing at a pubsub node (a post's comments link).
({JID jid, String node})? parseMicroblogPubsubUri(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  final uri = XmppUri.tryParse(raw);
  if (uri == null) return null;
  final node = uri.params['node'];
  if (node == null || node.isEmpty) return null;
  return (jid: uri.jid.toBare(), node: node);
}

/// Share URI for a post: `xmpp:owner?;node=urn:xmpp:microblog:0;item=id`.
String microblogPostShareUri({
  required String ownerJid,
  required String postId,
}) {
  final owner = _bareJid(ownerJid) ?? ownerJid.trim();
  return 'xmpp:${_escapeXmppUriJid(owner)}?;node=$microblogNode;'
      'item=${Uri.encodeComponent(postId)}';
}

/// Hashtags in [text], without `#`, lower-cased and de-duplicated in order.
List<String> extractHashtags(String text) {
  final tags = <String>[];
  if (text.isEmpty) return tags;
  final matches = _hashtagPattern.allMatches(text);
  for (final match in matches) {
    final tag = match.group(1)!.toLowerCase();
    if (!tags.contains(tag)) tags.add(tag);
  }
  return tags;
}

final RegExp _hashtagPattern = RegExp(
  r'(?<![\p{L}\p{N}_#@/&])#([\p{L}\p{N}_]+)',
  unicode: true,
);

/// Converts an Atom text construct (RFC 4287 §3.1: `text`, `html` or `xhtml`)
/// into Markdown, or null when it carries no text.
String? atomTextToMarkdown(XMLNode? construct) {
  if (construct == null) return null;
  final type = (construct.attributes['type'] as String? ?? '').toLowerCase();
  final String? result;
  if (type == 'xhtml') {
    final div =
        construct.firstTag('div', xmlns: xhtmlXmlns) ??
        construct.firstTag('div') ??
        construct;
    final out = StringBuffer();
    _appendXhtmlChildren(div, out, _ListState());
    result = _tidy(out.toString());
  } else if (type == 'html' || type == 'text/html') {
    result = _tidy(_htmlToText(construct.innerText()));
  } else {
    result = construct.innerText();
  }
  final trimmed = result?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

String? _tidy(String? value) {
  if (value == null) return null;
  final lines = <String>[];
  for (final line in value.split('\n')) {
    lines.add(line.replaceAll(RegExp(r'^ +| +$'), ''));
  }
  return lines.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

String? _htmlToText(String? html) {
  if (html == null) return null;
  var s = html
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(
        RegExp('</(p|div|li|h[1-6]|blockquote)>', caseSensitive: false),
        '\n\n',
      );
  s = s.replaceAll(RegExp('<[^>]*>'), '');
  s = s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&');
  return s;
}

class _ListState {
  bool ordered = false;
  int counter = 0;
}

void _appendXhtmlChildren(XMLNode element, StringBuffer out, _ListState list) {
  for (final child in element.children) {
    _appendXhtmlElement(child, out, list);
  }
  if (element.children.isEmpty && element.innerText().isNotEmpty) {
    out.write(element.innerText());
  }
}

void _appendXhtmlElement(XMLNode element, StringBuffer out, _ListState list) {
  final name = element.tag.toLowerCase();
  switch (name) {
    case 'br':
      out.write('\n');
    case 'p':
    case 'div':
    case 'section':
    case 'article':
    case 'figure':
    case 'figcaption':
      _block(out);
      _appendXhtmlChildren(element, out, list);
      _block(out);
    case 'h1':
    case 'h2':
    case 'h3':
    case 'h4':
    case 'h5':
    case 'h6':
      _block(out);
      out
        ..write('#' * int.parse(name.substring(1)))
        ..write(' ')
        ..write(_inlineXhtml(element, list));
      _block(out);
    case 'blockquote':
      _block(out);
      final inner = _tidy(_inlineXhtml(element, list)) ?? '';
      for (final line in inner.split('\n')) {
        out.write('> $line\n');
      }
      _block(out);
    case 'pre':
      _block(out);
      out
        ..write('```\n')
        ..write(element.innerText().trim())
        ..write('\n```');
      _block(out);
    case 'ul':
    case 'ol':
      _block(out);
      final nested = _ListState()..ordered = name == 'ol';
      _appendXhtmlChildren(element, out, nested);
      _block(out);
    case 'li':
      _lineBreak(out);
      if (list.ordered) {
        out.write('${++list.counter}. ');
      } else {
        out.write('- ');
      }
      out
        ..write(_inlineXhtml(element, list).trim())
        ..write('\n');
    case 'strong':
    case 'b':
      _wrap(out, '**', _inlineXhtml(element, list));
    case 'em':
    case 'i':
      _wrap(out, '*', _inlineXhtml(element, list));
    case 'del':
    case 's':
      _wrap(out, '~~', _inlineXhtml(element, list));
    case 'code':
      _wrap(out, '`', element.innerText());
    case 'a':
      final href = element.attributes['href'] as String?;
      final text = _inlineXhtml(element, list).trim();
      if (_isSafeLink(href)) {
        final label = text.isEmpty ? href! : text;
        if (label == href) {
          out.write(href);
        } else {
          out
            ..write('[')
            ..write(label.replaceAll(']', r'\]'))
            ..write('](')
            ..write(href!.replaceAll(')', '%29'))
            ..write(')');
        }
      } else {
        out.write(text);
      }
    case 'img':
      final src = element.attributes['src'] as String?;
      final alt = (element.attributes['alt'] as String? ?? '').trim();
      if (_isSafeLink(src)) {
        out
          ..write('[')
          ..write(alt.isEmpty ? src! : alt.replaceAll(']', r'\]'))
          ..write('](')
          ..write(src!.replaceAll(')', '%29'))
          ..write(')');
      } else {
        out.write(alt);
      }
    case 'script':
    case 'style':
      break;
    default:
      _appendXhtmlChildren(element, out, list);
  }
}

String _inlineXhtml(XMLNode element, _ListState list) {
  final sb = StringBuffer();
  _appendXhtmlChildren(element, sb, list);
  return sb.toString();
}

void _wrap(StringBuffer out, String marker, String? text) {
  final trimmed = text?.trim() ?? '';
  if (trimmed.isEmpty) return;
  out
    ..write(marker)
    ..write(trimmed)
    ..write(marker);
}

bool _isSafeLink(String? href) {
  if (href == null) return false;
  final lower = href.trim().toLowerCase();
  return lower.startsWith('https://') ||
      lower.startsWith('http://') ||
      lower.startsWith('xmpp:');
}

void _block(StringBuffer out) {
  while (out.isNotEmpty && out.toString().endsWith(' ')) {
    final text = out.toString();
    out
      ..clear()
      ..write(text.replaceFirst(RegExp(r' +$'), ''));
  }
  if (out.isEmpty) return;
  final text = out.toString();
  if (!text.endsWith('\n')) out.write('\n');
  final current = out.toString();
  if (current.length < 2 || !current.endsWith('\n\n')) out.write('\n');
}

void _lineBreak(StringBuffer out) {
  final text = out.toString().replaceFirst(RegExp(r' +$'), '');
  out
    ..clear()
    ..write(text);
  if (out.isNotEmpty && !out.toString().endsWith('\n')) out.write('\n');
}

String? _appendCategories(XMLNode entry, String title, String content) {
  final tags = StringBuffer();
  final existing = '${title.toLowerCase()} ${content.toLowerCase()}';
  for (final child in entry.findTags('category', xmlns: atomXmlns)) {
    final raw = child.attributes['term'];
    if (raw is! String) continue;
    final term = raw.trim().replaceAll(RegExp(r'[\s#]+'), '');
    if (term.isEmpty) continue;
    if (existing.contains('#${term.toLowerCase()}')) continue;
    if (tags.toString().contains('#$term ')) continue;
    tags.write('#$term ');
  }
  if (tags.isEmpty) return content;
  final line = tags.toString().trim();
  return content.isEmpty ? line : '$content\n\n$line';
}

XMLNode? _preferredContent(XMLNode entry) {
  XMLNode? fallback;
  for (final child in entry.findTags('content', xmlns: atomXmlns)) {
    final type = (child.attributes['type'] as String? ?? '').toLowerCase();
    if ((type.isEmpty || type == 'text') &&
        child.innerText().trim().isNotEmpty) {
      return child;
    }
    fallback ??= child;
  }
  return fallback;
}

XMLNode? _atomEntry(XMLNode payload) {
  if (payload.tag == 'entry') return payload;
  if (payload.tag != 'item') return null;
  return payload.firstTag('entry', xmlns: atomXmlns) ??
      payload.firstTag('entry');
}

DateTime? _parseAtomDate(String? value) {
  if (value == null || value.trim().isEmpty) return null;
  return DateTime.tryParse(value.trim())?.toUtc();
}

String _atomTimestamp(DateTime value) {
  final utc = value.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  String three(int n) => n.toString().padLeft(3, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-'
      '${two(utc.day)}T${two(utc.hour)}:${two(utc.minute)}:'
      '${two(utc.second)}.${three(utc.millisecond)}Z';
}

String _atomDay(DateTime value) {
  final utc = value.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-'
      '${two(utc.day)}';
}

String? _bareJid(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final jid = _tryJid(trimmed);
  return jid?.toBare().toString();
}

JID? _tryJid(String raw) {
  try {
    final jid = JID.fromString(raw).toBare();
    if (jid.domain.isEmpty) return null;
    return jid;
  } catch (_) {
    return null;
  }
}

bool _sameJid(String a, String b) =>
    a.trim().toLowerCase() == b.trim().toLowerCase();

String? _authorJidFromUri(String uri) {
  final parsed = XmppUri.tryParse(uri);
  if (parsed != null) return parsed.jid.toBare().toString();
  final raw = uri.substring(5);
  if (raw.isEmpty) return null;
  try {
    return _bareJid(Uri.decodeComponent(raw));
  } catch (_) {
    return _bareJid(raw);
  }
}

String _domainPart(String jid) {
  final at = jid.indexOf('@');
  final slash = jid.indexOf('/');
  final end = slash >= 0 ? slash : jid.length;
  return at >= 0 && at < end
      ? jid.substring(at + 1, end)
      : jid.substring(0, end);
}

/// Percent-encodes the JID path of an `xmpp:` URI like monocles
/// `XmppUriEscaper.escape` (keeps `@`, `/`, `+` and unreserved characters).
String _escapeXmppUriJid(String value) {
  final bytes = <int>[];
  for (final rune in value.runes) {
    if (rune < 0x80) {
      bytes.add(rune);
    } else if (rune < 0x800) {
      bytes
        ..add(0xC0 | (rune >> 6))
        ..add(0x80 | (rune & 0x3F));
    } else if (rune < 0x10000) {
      bytes
        ..add(0xE0 | (rune >> 12))
        ..add(0x80 | ((rune >> 6) & 0x3F))
        ..add(0x80 | (rune & 0x3F));
    } else {
      bytes
        ..add(0xF0 | (rune >> 18))
        ..add(0x80 | ((rune >> 12) & 0x3F))
        ..add(0x80 | ((rune >> 6) & 0x3F))
        ..add(0x80 | (rune & 0x3F));
    }
  }
  const hex = '0123456789ABCDEF';
  final out = StringBuffer();
  for (final b in bytes) {
    final char = String.fromCharCode(b);
    final safe =
        (b >= 0x41 && b <= 0x5A) ||
        (b >= 0x61 && b <= 0x7A) ||
        (b >= 0x30 && b <= 0x39) ||
        "-_.!~*'()@/+".contains(char);
    if (safe) {
      out.write(char);
    } else {
      out
        ..write('%')
        ..write(hex[b >> 4])
        ..write(hex[b & 0x0F]);
    }
  }
  return out.toString();
}

// ---------------------------------------------------------------------------
// Markdown → XHTML <div> for the Atom xhtml content construct.
// ---------------------------------------------------------------------------

/// Renders Markdown into an XHTML `<div>` (safe links only, no raw HTML).
XMLNode markdownToXhtmlDiv(String markdown) {
  final div = XMLNode.xmlns(
    tag: 'div',
    xmlns: xhtmlXmlns,
    children: <XMLNode>[],
  );
  final trimmed = markdown.trim();
  if (trimmed.isEmpty) return div;
  final lines = trimmed.split('\n');
  var index = 0;
  while (index < lines.length) {
    final line = lines[index];
    if (line.trim().isEmpty) {
      index++;
      continue;
    }
    final fence = RegExp('^```').firstMatch(line.trimLeft());
    if (fence != null) {
      final code = StringBuffer();
      index++;
      while (index < lines.length &&
          !lines[index].trimLeft().startsWith('```')) {
        if (code.isNotEmpty) code.write('\n');
        code.write(lines[index]);
        index++;
      }
      if (index < lines.length) index++;
      div.addChild(
        XMLNode(
          tag: 'pre',
          children: [XMLNode(tag: 'code', text: code.toString())],
        ),
      );
      continue;
    }
    final heading = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(line);
    if (heading != null) {
      final level = heading.group(1)!.length;
      div.addChild(
        XMLNode(tag: 'h$level', children: _markdownInline(heading.group(2)!)),
      );
      index++;
      continue;
    }
    if (RegExp(r'^\s*>\s?').hasMatch(line)) {
      final inner = <String>[];
      while (index < lines.length &&
          RegExp(r'^\s*>\s?').hasMatch(lines[index])) {
        inner.add(lines[index].replaceFirst(RegExp(r'^\s*>\s?'), ''));
        index++;
      }
      div.addChild(
        XMLNode(
          tag: 'blockquote',
          children: [
            XMLNode(tag: 'p', children: _markdownInline(inner.join('\n'))),
          ],
        ),
      );
      continue;
    }
    final bullet = RegExp(r'^\s*[-*+]\s+(.*)$').firstMatch(line);
    final ordered = RegExp(r'^\s*\d+[.)]\s+(.*)$').firstMatch(line);
    if (bullet != null || ordered != null) {
      final isOrdered = ordered != null;
      final list = XMLNode(tag: isOrdered ? 'ol' : 'ul', children: <XMLNode>[]);
      final pattern = isOrdered
          ? RegExp(r'^\s*\d+[.)]\s+(.*)$')
          : RegExp(r'^\s*[-*+]\s+(.*)$');
      while (index < lines.length) {
        final match = pattern.firstMatch(lines[index]);
        if (match == null) break;
        list.addChild(
          XMLNode(tag: 'li', children: _markdownInline(match.group(1)!)),
        );
        index++;
      }
      div.addChild(list);
      continue;
    }
    final paragraph = <String>[];
    while (index < lines.length) {
      final current = lines[index];
      if (current.trim().isEmpty ||
          RegExp('^```').hasMatch(current.trimLeft()) ||
          RegExp(r'^#{1,6}\s+').hasMatch(current) ||
          RegExp(r'^\s*>\s?').hasMatch(current) ||
          RegExp(r'^\s*[-*+]\s+').hasMatch(current) ||
          RegExp(r'^\s*\d+[.)]\s+').hasMatch(current)) {
        break;
      }
      paragraph.add(current);
      index++;
    }
    final children = <XMLNode>[];
    for (var i = 0; i < paragraph.length; i++) {
      if (i > 0) children.add(XMLNode(tag: 'br'));
      children.addAll(_markdownInline(paragraph[i]));
    }
    div.addChild(XMLNode(tag: 'p', children: children));
  }
  return div;
}

final RegExp _inlinePattern = RegExp(
  r'\*\*([^*]+)\*\*|__([^_]+)__|~~([^~]+)~~|`([^`]+)`|'
  r'\[([^\]]+)\]\(([^)\s]+)\)|!\[([^\]]*)\]\(([^)\s]+)\)|'
  r'https?://[^\s<>]+|\*([^*\n]+)\*|_([^_\n]+)_',
);

bool _safeMarkdownLink(String href) {
  final lower = href.trim().toLowerCase();
  return lower.startsWith('https://') ||
      lower.startsWith('http://') ||
      lower.startsWith('xmpp:');
}

List<XMLNode> _markdownInline(String text) {
  final out = <XMLNode>[];
  var cursor = 0;
  for (final match in _inlinePattern.allMatches(text)) {
    if (match.start > cursor) {
      out.add(XMLNode(tag: 'span', text: text.substring(cursor, match.start)));
    }
    final whole = match.group(0)!;
    if (match.group(1) != null || match.group(2) != null) {
      final inner = match.group(1) ?? match.group(2)!;
      final node = XMLNode(tag: 'strong', children: _markdownInline(inner));
      out.add(node);
    } else if (match.group(3) != null) {
      out.add(XMLNode(tag: 'del', children: _markdownInline(match.group(3)!)));
    } else if (match.group(4) != null) {
      out.add(XMLNode(tag: 'code', text: match.group(4)));
    } else if (match.group(5) != null) {
      final label = match.group(5)!;
      final href = match.group(6)!;
      if (_safeMarkdownLink(href)) {
        out.add(
          XMLNode(
            tag: 'a',
            attributes: {'href': href},
            children: _markdownInline(label),
          ),
        );
      } else {
        out.add(XMLNode(tag: 'span', text: label));
      }
    } else if (match.group(8) != null) {
      final alt = match.group(7) ?? '';
      final src = match.group(8)!;
      if (_safeMarkdownLink(src)) {
        out.add(
          XMLNode(
            tag: 'a',
            attributes: {'href': src},
            text: alt.isEmpty ? src : alt,
          ),
        );
      } else if (alt.isNotEmpty) {
        out.add(XMLNode(tag: 'span', text: alt));
      }
    } else if (whole.startsWith('http://') || whole.startsWith('https://')) {
      final trimmed = whole.replaceFirst(RegExp(r'[.,;:!?)]+$'), '');
      out.add(XMLNode(tag: 'a', attributes: {'href': trimmed}, text: trimmed));
      if (trimmed.length < whole.length) {
        out.add(XMLNode(tag: 'span', text: whole.substring(trimmed.length)));
      }
    } else {
      final inner = match.group(9) ?? match.group(10)!;
      out.add(XMLNode(tag: 'em', children: _markdownInline(inner)));
    }
    cursor = match.end;
  }
  if (cursor < text.length) {
    out.add(XMLNode(tag: 'span', text: text.substring(cursor)));
  }
  return out;
}
