import 'package:test/test.dart';
import 'package:xml/xml.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';

String? _fieldValue(XMLNode form, String name) {
  for (final field in form.findTags('field')) {
    if (field.attributes['var'] == name) {
      return field.firstTag('value')?.innerText();
    }
  }
  return null;
}

void main() {
  final atomItem = XMLNode.fromString('''
    <item id="post-1" xmlns="http://jabber.org/protocol/pubsub">
      <entry xmlns="http://www.w3.org/2005/Atom">
        <id>tag:example.org,2026-12-25:post-1</id>
        <title type="text">Hello world</title>
        <content type="text">Body with #rust</content>
        <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>fallback</p></div></content>
        <link rel="replies" title="comments" href="xmpp:alice@example.org?;node=urn:xmpp:microblog:0:comments/post-1" />
        <link rel="enclosure" href="https://files.example.org/a.png" type="image/png" />
        <link rel="related" href="https://example.org/story" />
        <author><name>Alice</name><uri>xmpp:alice@example.org</uri></author>
        <published>2026-12-25T10:00:00Z</published>
        <category term="open" />
        <category term="rust" />
      </entry>
    </item>
  ''');

  test('parses XEP-0277 entries, categories and links', () {
    final entry = atomItem.firstTag('entry')!;
    final post = parseMicroblogPost(
      entry,
      itemId: 'post-1',
      publisher: 'alice@example.org',
    );
    expect(post, isNotNull);
    expect(post!.id, 'post-1');
    expect(post.author, 'alice@example.org');
    expect(post.title, 'Hello world');
    // The Markdown text construct wins over the rendered XHTML one and Atom
    // category tags are appended as hashtags.
    expect(post.content, 'Body with #rust\n\n#open');
    expect(post.published, DateTime.utc(2026, 12, 25, 10));
    expect(
      post.commentsNodeUri,
      'xmpp:alice@example.org?;node=urn:xmpp:microblog:0:comments/post-1',
    );
    expect(post.attachmentUrl, 'https://files.example.org/a.png');
    expect(post.attachmentType, 'image/png');
    expect(post.linkUrl, 'https://example.org/story');
  });

  test('rejects posts whose Atom author does not match the publisher', () {
    final entry = atomItem.firstTag('entry')!;
    expect(
      parseMicroblogPost(
        entry,
        itemId: 'post-1',
        publisher: 'mallory@example.org',
      ),
      isNull,
    );
  });

  test('uses updated when published is absent', () {
    final payload = XMLNode.fromString('''
      <entry xmlns="http://www.w3.org/2005/Atom">
        <title type="text">Edited</title>
        <updated>2026-12-26T01:02:03Z</updated>
        <author><uri>xmpp:alice@example.org</uri></author>
      </entry>
    ''');
    final post = parseMicroblogPost(
      payload,
      itemId: 'p2',
      publisher: 'alice@example.org',
    );
    expect(post, isNotNull);
    expect(post!.published, DateTime.utc(2026, 12, 26, 1, 2, 3));
  });

  test('parses comments and rejects publisher/author mismatch', () {
    final payload = XMLNode.fromString('''
      <entry xmlns="http://www.w3.org/2005/Atom">
        <title type="text">Nice post</title>
        <author><name>Bob</name><uri>xmpp:bob@example.org</uri></author>
        <published>2026-12-25T11:00:00Z</published>
      </entry>
    ''');
    final comment = parseMicroblogComment(
      payload,
      itemId: 'c1',
      stampedPublisher: 'bob@example.org',
    );
    expect(comment, isNotNull);
    expect(comment!.title, 'Nice post');
    expect(comment.author, 'bob@example.org');
    expect(comment.isLike, isFalse);
    expect(
      parseMicroblogComment(
        payload,
        itemId: 'c1',
        stampedPublisher: 'mallory@example.org',
      ),
      isNull,
    );
    final like = parseMicroblogComment(
      XMLNode.fromString('''
        <entry xmlns="http://www.w3.org/2005/Atom">
          <title type="text">♥</title>
          <author><uri>xmpp:bob@example.org</uri></author>
        </entry>
      '''),
      itemId: 'l1',
    );
    expect(like, isNotNull);
    expect(like!.isLike, isTrue);
  });

  test('builds an interoperable entry with comments link and XHTML', () {
    final updated = DateTime.utc(2026, 12, 25, 12);
    final published = DateTime.utc(2025, 1, 2, 3, 4);
    final entry = buildMicroblogEntry(
      postId: 'p1',
      ownerJid: 'alice@example.org',
      updated: updated,
      published: published,
      displayName: 'Alice',
      title: 'Hi #test',
      content: '**bold** and [link](https://example.org) #test',
      attachmentUrl: 'https://files.example.org/a.png',
      attachmentType: 'image/png',
      linkUrl: 'https://example.org',
    );
    final xml = entry.toXml();
    expect(xml, contains("term='test'"));
    expect(xml, contains("rel='replies'"));
    expect(xml, contains("title='comments'"));
    expect(xml, contains("type='xhtml'"));
    expect(xml, contains('<strong '));

    final parsed = parseMicroblogPost(
      XMLNode.fromString(xml),
      itemId: 'p1',
      publisher: 'alice@example.org',
    );
    expect(parsed, isNotNull);
    expect(parsed!.published, published);
    expect(parsed.title, 'Hi #test');
    expect(parsed.content, '**bold** and [link](https://example.org) #test');
    expect(parsed.attachmentUrl, 'https://files.example.org/a.png');
    expect(parsed.linkUrl, 'https://example.org');
    expect(parseMicroblogPubsubUri(parsed.commentsNodeUri), (
      jid: JID.fromString('alice@example.org'),
      node: 'urn:xmpp:microblog:0:comments/p1',
    ));
  });

  test('builds comment entries', () {
    final now = DateTime.utc(2026, 12, 25, 12);
    final entry = buildMicroblogCommentEntry(
      commentId: 'c1',
      ownerJid: 'bob@example.org',
      text: 'Hello',
      updated: now,
      displayName: 'Bob',
    );
    final xml = entry.toXml();
    expect(xml, contains('comments-c1'));
    final parsed = parseMicroblogComment(XMLNode.fromString(xml), itemId: 'c1');
    expect(parsed, isNotNull);
    expect(parsed!.title, 'Hello');
    expect(parsed.author, 'bob@example.org');
    expect(parsed.published, now);
  });

  test('node configuration forms carry the XEP-0277 fields', () {
    final microblog = buildMicroblogNodeConfigXml();
    expect(microblog.tag, 'x');
    expect(microblog.attributes['type'], 'submit');
    expect(_fieldValue(microblog, 'pubsub#type'), microblogNode);
    expect(_fieldValue(microblog, 'pubsub#access_model'), 'presence');
    expect(_fieldValue(microblog, 'pubsub#max_items'), 'max');
    expect(_fieldValue(microblog, 'pubsub#deliver_payloads'), '0');

    final comments = buildMicroblogCommentsNodeConfigXml(
      maxItems: '1000',
      accessModel: 'roster',
      rosterGroups: ['Friends'],
    );
    expect(_fieldValue(comments, 'pubsub#max_items'), '1000');
    expect(_fieldValue(comments, 'pubsub#access_model'), 'roster');
    expect(_fieldValue(comments, 'pubsub#itempublisher'), '1');
    expect(_fieldValue(comments, 'pubsub#roster_groups_allowed'), 'Friends');
    final withoutStamp = buildMicroblogCommentsNodeConfigXml(
      includeItemPublisher: false,
    );
    expect(_fieldValue(withoutStamp, 'pubsub#itempublisher'), isNull);
    expect(_fieldValue(withoutStamp, 'pubsub#publish_model'), 'open');
  });

  test('XMPP share URIs and comments links round-trip', () {
    final share = microblogPostShareUri(
      ownerJid: 'alice@example.org',
      postId: 'post-1',
    );
    expect(parseMicroblogPubsubUri(share), (
      jid: JID.fromString('alice@example.org'),
      node: microblogNode,
    ));
    expect(
      parseMicroblogPubsubUri(
        'xmpp:alice@example.org?;node=urn%3Axmpp%3Amicroblog%3A0%3Acomments%2Fpost-1',
      ),
      (
        jid: JID.fromString('alice@example.org'),
        node: 'urn:xmpp:microblog:0:comments/post-1',
      ),
    );
    expect(parseMicroblogPubsubUri('https://example.org'), isNull);
  });

  test('markdown to XHTML keeps blocks and rejects unsafe links', () {
    final div = markdownToXhtmlDiv(
      '# Title\n\nHello **bold** [safe](https://example.org) '
      '[bad](javascript:alert(1))\n- one\n- two\n> quote',
    );
    final xml = div.toXml();
    expect(xml, contains('<h1 '));
    expect(xml, contains('<strong '));
    expect(xml, contains("<a href='https://example.org'>"));
    expect(xml, isNot(contains('javascript:alert')));
    expect(xml, contains('bad'));
    expect(xml, contains('<ul '));
    expect(xml, contains('<blockquote '));
    // Must stay well-formed.
    expect(() => XmlDocument.parse(xml), returnsNormally);
  });

  test('hashtags are extracted once in order', () {
    expect(extractHashtags('Hello #Rust and #rust and #开放 and #open!'), [
      'rust',
      '开放',
      'open',
    ]);
  });

  test('pubsub create and retract carry XEP-0277 node options', () async {
    final sent = <String>[];
    final holder = TestingManagerHolder(
      sendStanza: (details) async {
        sent.add(details.stanza.toXml());
        return XMLNode.fromString("<iq type='result'/>");
      },
    );
    final manager = PubSubManager();
    await holder.register([manager]);
    final jid = JID.fromString('alice@example.org');
    final created = await manager.createNode(
      jid,
      microblogNode,
      buildMicroblogNodeConfigXml(),
    );
    expect(created.isType<bool>(), isTrue);
    expect(sent[0], contains("create node='urn:xmpp:microblog:0'"));
    expect(sent[0], contains("xmlns='jabber:x:data'"));
    expect(sent[0], contains("var='pubsub#type'"));
    final retracted = await manager.retract(
      jid,
      microblogNode,
      'post-1',
      notify: true,
    );
    expect(retracted.isType<bool>(), isTrue);
    expect(
      sent[1],
      contains("retract node='urn:xmpp:microblog:0' notify='true'"),
    );
    expect(sent[1], contains("item id='post-1'"));
  });
}
