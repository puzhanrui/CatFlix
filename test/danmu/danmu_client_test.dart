import 'dart:convert';
import 'dart:io';

import 'package:catflix/danmu/danmu_client.dart';
import 'package:catflix/danmu/danmu_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

const _logChannel = MethodChannel('com.catflix.catflix/log');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_logChannel, (call) async => true);
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_logChannel, null);
  });

  late HttpServer server;
  late String root;
  late DanmuClient client;
  late http.Client httpClient;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = 'http://${server.address.address}:${server.port}';
    httpClient = http.Client();
    client = DanmuClient(client: httpClient);
  });

  tearDown(() async {
    httpClient.close();
    await server.close(force: true);
  });

  DanmuSource source() => DanmuSource(
        id: 'test',
        name: 'test',
        root: root,
        type: DanmuSourceType.logvar,
      );

  test('title variants keep the original first and remove quality suffixes', () {
    expect(
      DanmuClient.titleVariants('示例影片【电视剧】 1080P'),
      containsAllInOrder(['示例影片【电视剧】 1080P', '示例影片']),
    );
  });

  test('does not match an unrelated anime returned by search', () async {
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'animes': [
          {'animeId': 'wrong', 'animeTitle': 'Completely Different'}
        ]
      }));
      await request.response.close();
    });

    await expectLater(
      client.fetchFromSource(source(), title: 'Wanted Title', episode: 1),
      throwsA(isA<DanmuException>()),
    );
  });

  test('does not guess an episode from its list position', () async {
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path.endsWith('/search/anime')) {
        request.response.write(jsonEncode({
          'animes': [
            {'animeId': 'anime-1', 'animeTitle': 'Wanted Title'}
          ]
        }));
      } else if (request.uri.path.endsWith('/bangumi/anime-1')) {
        request.response.write(jsonEncode({
          'episodes': [
            {'episodeId': 'ep-1', 'episodeTitle': '第1集'},
            {'episodeId': 'ep-3', 'episodeTitle': '第3集'}
          ]
        }));
      } else {
        fail('Comments endpoint must not be called for an unmatched episode');
      }
      await request.response.close();
    });

    await expectLater(
      client.fetchFromSource(source(), title: 'Wanted Title', episode: 2),
      throwsA(isA<DanmuException>()),
    );
  });
}
