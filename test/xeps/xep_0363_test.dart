import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';

void main() {
  test('upload retries an incomplete sweep and shares the next result', () async {
    final disco = DiscoManager([]);
    final upload = HttpFileUploadManager();
    var calls = 0;
    var removed = false;
    final holder = TestingManagerHolder(
      sendStanza: (details) async {
        calls++;
        final request = details.stanza;
        if (request.firstTag('query')!.attributes['xmlns'] == discoItemsXmlns) {
          if (removed) {
            return XMLNode.fromString(
              "<iq type='result'><query xmlns='$discoItemsXmlns'/></iq>",
            );
          }
          return XMLNode.fromString(
            "<iq type='result'><query xmlns='$discoItemsXmlns'><item jid='upload.example.org'/></query></iq>",
          );
        }
        if (request.to == 'upload.example.org') {
          if (calls == 3) return null;
          return XMLNode.fromString(
            "<iq type='result'><query xmlns='$discoInfoXmlns'><identity category='store' type='file'/><feature var='$httpFileUploadXmlns'/></query></iq>",
          );
        }
        return XMLNode.fromString(
          "<iq type='result'><query xmlns='$discoInfoXmlns'/></iq>",
        );
      },
    );
    await holder.register([disco, upload]);
    expect(await upload.isSupported(), isFalse);
    expect(await upload.isSupported(), isTrue);
    await disco.ensureDiscoSweep();
    expect(await upload.isSupported(), isTrue);
    expect(calls, 5);
    removed = true;
    await disco.performDiscoSweep();
    expect(await upload.isSupported(), isFalse);
    expect(calls, 6);
  });

  test(
    'a failed items query does not hide upload on the server itself',
    () async {
      final holder = TestingManagerHolder(
        sendStanza: (details) async {
          if (details.stanza.firstTag('query')!.attributes['xmlns'] ==
              discoItemsXmlns) {
            return null;
          }
          return XMLNode.fromString(
            "<iq type='result'><query xmlns='$discoInfoXmlns'><identity category='store' type='file'/><feature var='$httpFileUploadXmlns'/></query></iq>",
          );
        },
      );
      final upload = HttpFileUploadManager();
      await holder.register([DiscoManager([]), upload]);
      expect(await upload.isSupported(), isTrue);
    },
  );

  test('slot reads PUT headers and handles incomplete replies', () async {
    final upload = HttpFileUploadManager();
    XMLNode? reply;
    final holder = TestingManagerHolder(
      sendStanza: (details) async {
        final query = details.stanza.firstTag('query');
        if (query == null) return reply;
        return XMLNode.fromString(
          query.attributes['xmlns'] == discoItemsXmlns
              ? "<iq type='result'><query xmlns='$discoItemsXmlns'/></iq>"
              : "<iq type='result'><query xmlns='$discoInfoXmlns'><identity category='store' type='file'/><feature var='$httpFileUploadXmlns'/></query></iq>",
        );
      },
    );
    await holder.register([DiscoManager([]), upload]);
    Future<Result<HttpFileUploadSlot, HttpFileUploadError>> request() =>
        upload.requestUploadSlot('file', 12);
    expect((await request()).isType<HttpFileUploadError>(), isTrue);
    reply = XMLNode.fromString(
      "<iq type='result'><slot xmlns='$httpFileUploadXmlns'><put/></slot></iq>",
    );
    expect((await request()).isType<HttpFileUploadError>(), isTrue);
    reply = XMLNode.fromString('''
      <iq type="result"><slot xmlns="$httpFileUploadXmlns">
        <put url="https://files.example.org/put">
          <header name="Authorization">Bearer fixture</header>
          <header name="Host">ignored</header>
        </put>
        <get url="https://files.example.org/get"/>
      </slot></iq>''');
    final slot = (await request()).get<HttpFileUploadSlot>();
    expect(slot.headers, {'Authorization': 'Bearer fixture'});
    expect(slot.getUrl, 'https://files.example.org/get');
  });

  group('Test the XEP-0363 header preparation', () {
    test('invariance', () {
      final headers = {
        'authorization': 'Basic Base64String==',
        'cookie': 'foo=bar; user=romeo',
      };
      expect(prepareHeaders(headers), headers);
    });
    test('invariance through uppercase', () {
      final headers = {
        'Authorization': 'Basic Base64String==',
        'Cookie': 'foo=bar; user=romeo',
      };
      expect(prepareHeaders(headers), headers);
    });
    test('remove unspecified headers', () {
      final headers = {
        'Authorization': 'Basic Base64String==',
        'Cookie': 'foo=bar; user=romeo',
        'X-Tracking': 'Base64String==',
      };
      expect(prepareHeaders(headers), {
        'Authorization': 'Basic Base64String==',
        'Cookie': 'foo=bar; user=romeo',
      });
    });
    test('remove newlines', () {
      final headers = {
        'Authorization': '\n\nBasic Base64String==\n\n',
        '\nCookie\r\n': 'foo=bar; user=romeo',
      };
      expect(prepareHeaders(headers), {
        'Authorization': 'Basic Base64String==',
        'Cookie': 'foo=bar; user=romeo',
      });
    });
  });
}
