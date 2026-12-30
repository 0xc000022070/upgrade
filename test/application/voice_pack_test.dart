import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/data/database.dart';
import 'package:upgrade/data/repositories/settings_repository.dart';
import 'package:upgrade/features/settings/voice_block.dart';
import 'package:upgrade/platform/voice/voice_model.dart';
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

  ModelStore store({
    List<ModelFile>? files,
    VoiceModel model = VoiceModel.parakeet,
  }) => ModelStore(
    directory: Directory(p.join(scratch.path, 'models', model.directory)),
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

  test('a gzipped file is kept unpacked', () async {
    served['tokens.txt.gz'] = Uint8List.fromList(gzip.encode(_tokens));
    final model = ModelStore(
      directory: Directory(p.join(scratch.path, 'models', 'packed')),
      files: [_file('tokens.txt', _tokens)],
      url: (file) => Uri.http('127.0.0.1:${server.port}', '/m/${file.name}.gz'),
    );
    await model.fetch((_) {});
    expect(await model.ready(), isTrue);
    expect(await File(model.path(model.files.first)).readAsBytes(), _tokens);
  });

  group('the toggle', () {
    late AppDatabase db;
    late ProviderContainer container;
    final parakeet = voiceModelProvider(VoiceModel.parakeet);
    final tinyAsr = voiceModelProvider(VoiceModel.tinyAsr);

    ProviderContainer open() => ProviderContainer(
      retry: noRetry,
      overrides: [
        databaseProvider.overrideWithValue(db),
        voicePackStoreProvider.overrideWith(
          (ref, model) async => store(model: model),
        ),
      ],
    );

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      container = open();
    });

    tearDown(() async {
      container.dispose();
      await db.close();
    });

    test('is off until the pack is fetched, and off deletes it', () async {
      final pack = container.read(parakeet.notifier);
      final pick = container.read(voiceProvider);
      expect(container.read(parakeet), isA<VoicePackOff>());
      expect(pick(), isNull);
      await pack.enable();
      expect(container.read(parakeet), isA<VoicePackReady>());
      expect(pick(), isNotNull);
      expect(pick(), same(pack.transcriber));
      await pack.disable();
      expect(container.read(parakeet), isA<VoicePackOff>());
      expect(pick(), isNull);
      expect(await store().ready(), isFalse);
    });

    test('reads on at launch when the files are already there', () async {
      await store().fetch((_) {});
      container.read(parakeet);
      for (
        var i = 0;
        i < 200 && container.read(parakeet) is! VoicePackReady;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(container.read(parakeet), isA<VoicePackReady>());
    });

    test('a failed fetch turns it off and says why', () async {
      served.remove('encoder.onnx');
      await container.read(parakeet.notifier).enable();
      final state = container.read(parakeet);
      expect(state, isA<VoicePackOff>());
      expect(voicePackSubtitle(VoiceModel.parakeet, state), 'DOWNLOAD FAILED');
    });

    test('either pack hears alone, and with both the pick does', () async {
      final pick = container.read(voiceProvider);
      final large = container.read(parakeet.notifier);
      final small = container.read(tinyAsr.notifier);
      await small.enable();
      expect(container.read(voicePackProvider), isA<VoicePackReady>());
      expect(pick(), same(small.transcriber));
      await large.enable();
      expect(pick(), same(large.transcriber));

      final left = large.transcriber;
      final choice = container.read(voiceChoiceProvider.notifier);
      await choice.choose(VoiceModel.tinyAsr);
      expect(pick(), same(small.transcriber));
      expect(large.transcriber, isNot(same(left)));

      await small.disable();
      expect(pick(), same(large.transcriber));
    });

    test('the pick is there at the next launch', () async {
      await container
          .read(voiceChoiceProvider.notifier)
          .choose(VoiceModel.tinyAsr);
      expect(
        await SettingsRepository(db)
            .text(SettingsRepository.voiceModel, orElse: ''),
        'tinyAsr',
      );
      final next = open();
      addTearDown(next.dispose);
      expect(next.read(voiceChoiceProvider), isNull);
      for (var i = 0; i < 200 && next.read(voiceChoiceProvider) == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(next.read(voiceChoiceProvider), VoiceModel.tinyAsr);
    });
  });

  test('the row says what its toggle costs and where it stands', () {
    String row(
      VoicePackState state, [
      VoiceModel model = VoiceModel.parakeet,
    ]) => voicePackSubtitle(model, state);
    expect(
      row(const VoicePackOff()),
      '671 MB DOWNLOAD · STAYS ON THE PHONE · 25 LANGUAGES',
    );
    expect(
      row(const VoicePackOff(), VoiceModel.tinyAsr),
      '44 MB DOWNLOAD · STAYS ON THE PHONE · EN ES IT PT',
    );
    expect(row(const VoicePackOff(fault: ModelFault.corrupt)), 'PACK CORRUPT');
    expect(row(const VoicePackFetching(0.426)), 'DOWNLOADING 42%');
    expect(row(const VoicePackReady()), 'INSTALLED · 671 MB · 25 LANGUAGES');
  });
}
