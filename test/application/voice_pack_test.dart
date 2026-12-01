import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/features/settings/voice_block.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';
import 'package:upgrade/application/providers.dart';

final _encoder = Uint8List.fromList(List.generate(70000, (i) => i % 251));
final _decoder = Uint8List.fromList(List.generate(9000, (i) => i % 13));
final _tokens = Uint8List.fromList('a 0\nb 1\n'.codeUnits);
final _joiner = Uint8List.fromList(List.generate(500, (i) => i % 7));
final _vad = Uint8List.fromList(List.generate(300, (i) => i % 5));

ModelFile _file(String name, Uint8List bytes) =>
    (name: name, bytes: bytes.length, sha256: sha256.convert(bytes).toString());

void main() {
  late HttpServer server;
  late Directory scratch;
  late Map<String, Uint8List> served;
  late List<String> asked;

  setUp(() async {
    HttpOverrides.global = null;
    scratch = await Directory.systemTemp.createTemp('voice');
    served = {
      'encoder.onnx': _encoder,
      'decoder.onnx': _decoder,
      'tokens.txt': _tokens,
      'joiner.onnx': _joiner,
      'vad.onnx': _vad,
    };
    asked = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final name = request.uri.pathSegments.last;
      asked.add(name);
      final body = served[name];
      if (body == null) {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        request.response.add(body);
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await scratch.delete(recursive: true);
  });

  ModelStore store({List<ModelFile>? files}) => ModelStore(
    directory: Directory(p.join(scratch.path, 'models', 'voice-pack')),
    files:
        files ??
        [
          _file('encoder.onnx', _encoder),
          _file('decoder.onnx', _decoder),
          _file('tokens.txt', _tokens),
          _file('joiner.onnx', _joiner),
          _file('vad.onnx', _vad),
        ],
    url: (file) => Uri.http('127.0.0.1:${server.port}', '/m/${file.name}'),
  );

  test('a fetch keeps every file and says how far it got', () async {
    final model = store();
    expect(await model.ready(), isFalse);
    final progress = <double>[];
    await model.fetch(progress.add);
    expect(await model.ready(), isTrue);
    expect(progress.last, 1);
    expect(progress, orderedEquals([...progress]..sort()));
    expect(await File(model.path(model.files.first)).readAsBytes(), _encoder);
  });

  test('a file already whole is not fetched again', () async {
    final model = store();
    await model.fetch((_) {});
    asked.clear();
    await model.fetch((_) {});
    expect(asked, isEmpty);
  });

  test('a digest that differs leaves nothing behind', () async {
    final model = store(
      files: [
        _file('encoder.onnx', _encoder),
        _file('decoder.onnx', _decoder),
        (name: 'tokens.txt', bytes: _tokens.length, sha256: '0' * 64),
      ],
    );
    await expectLater(
      model.fetch((_) {}),
      throwsA(
        isA<ModelFetchException>().having(
          (e) => e.fault,
          'fault',
          ModelFault.corrupt,
        ),
      ),
    );
    expect(await model.directory.exists(), isFalse);
  });

  test('a file the server does not have fails the fetch', () async {
    served.remove('tokens.txt');
    final model = store();
    await expectLater(
      model.fetch((_) {}),
      throwsA(
        isA<ModelFetchException>().having(
          (e) => e.fault,
          'fault',
          ModelFault.failed,
        ),
      ),
    );
    expect(await model.directory.exists(), isFalse);
  });

  group('the toggle', () {
    late ProviderContainer container;

    setUp(() {
      container = ProviderContainer(
        retry: noRetry,
        overrides: [
          voicePackStoreProvider.overrideWith((ref) async => store()),
        ],
      );
    });

    tearDown(() => container.dispose());

    test('is off until the pack is fetched, and off deletes it', () async {
      final pack = container.read(voicePackProvider.notifier);
      final pick = container.read(voiceProvider);
      expect(container.read(voicePackProvider), isA<VoicePackOff>());
      expect(pick(), isNull);
      await pack.enable();
      expect(container.read(voicePackProvider), isA<VoicePackReady>());
      expect(pick(), isNotNull);
      expect(pick(), same(pack.transcriber));
      await pack.disable();
      expect(container.read(voicePackProvider), isA<VoicePackOff>());
      expect(pick(), isNull);
      expect(await store().ready(), isFalse);
    });

    test('reads on at launch when the files are already there', () async {
      await store().fetch((_) {});
      container.read(voicePackProvider);
      for (
        var i = 0;
        i < 200 && container.read(voicePackProvider) is! VoicePackReady;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(container.read(voicePackProvider), isA<VoicePackReady>());
    });

    test('a failed fetch turns it off and says why', () async {
      served.remove('encoder.onnx');
      await container.read(voicePackProvider.notifier).enable();
      final state = container.read(voicePackProvider);
      expect(state, isA<VoicePackOff>());
      expect(voicePackSubtitle(state), 'DOWNLOAD FAILED');
    });
  });

  test('the row says what its toggle costs and where it stands', () {
    expect(
      voicePackSubtitle(const VoicePackOff()),
      '671 MB DOWNLOAD · STAYS ON THE PHONE',
    );
    expect(
      voicePackSubtitle(const VoicePackOff(fault: ModelFault.corrupt)),
      'PACK CORRUPT',
    );
    expect(
      voicePackSubtitle(const VoicePackFetching(0.426)),
      'DOWNLOADING 42%',
    );
    expect(voicePackSubtitle(const VoicePackReady()), 'INSTALLED · 671 MB');
  });
}
