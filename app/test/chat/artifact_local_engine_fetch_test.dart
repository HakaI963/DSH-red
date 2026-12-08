// The local engine runs in a chroot the app cannot read, so its artifact files
// are fetched from the engine's file API into the cache instead of being opened
// in place; a path the app can read still goes straight through.

import 'dart:io';

import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('test/artifact-local-engine');

const _artifact = Artifact(path: '/root/workspace/levi/README.md', origin: ArtifactOrigin.delivered, turn: 1);

/// The engine behind a local connection: what `workspaceFiles/*` answers.
class _Engine extends DshCarrier {
  _Engine({this.notFound = false});

  /// Answers `workspace-file/not-found` instead of the file.
  final bool notFound;

  static const bytes = [104, 105];
  final calls = <(String, Map<String, Object?>)>[];

  @override
  String get kind => 'memory';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    calls.add((endpoint, args));
    if (notFound) {
      return const RpcError(DshRemoteException('workspace-file/not-found', 'no entry at /root/workspace/levi'));
    }
    final stat = {'absolutePath': _artifact.path, 'version': 'v1', 'bytes': bytes.length};
    return switch (endpoint) {
      'workspaceFiles/stat' => RpcOk(stat),
      'workspaceFiles/readBytes' => RpcOk({...stat, 'offset': 0, 'data': bytes, 'eof': true}),
      _ => const RpcError(DshRemoteException('gateway/not-found', 'missing')),
    };
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnsupportedError('no streams');

  @override
  Future<void> close() async {}

  List<String> get methods => [for (final call in calls) call.$1];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory cache;
  late List<MethodCall> android;

  /// Answers `resolveGuest` with [guest] and records every `dsh/files` call.
  void mockAndroid(String? Function(String path) guest) {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      android.add(call);
      return call.method == 'resolveGuest' ? guest((call.arguments as Map)['path'] as String) : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  ArtifactFiles filesOn(_Engine engine) => ArtifactFiles(
    connection: HostConnection(client: DshClient.withCarrier(engine), isLocal: true),
    channel: const FilesChannel(_channel),
    cacheRoot: () async => cache,
  );

  setUp(() {
    cache = Directory.systemTemp.createTempSync('artifact-local-engine-');
    android = [];
  });
  tearDown(() => cache.deleteSync(recursive: true));

  test('a chroot file the resolver cannot see is downloaded from the engine into the cache', () async {
    mockAndroid((_) => null);
    final engine = _Engine();
    final progress = <double?>[];
    final file = await filesOn(engine).materialize('s1', _artifact, onProgress: progress.add);

    expect(file.path, startsWith('${cache.path}/artifacts/'));
    expect(file.path, endsWith('/README.md'));
    expect(file.readAsBytesSync(), _Engine.bytes);
    expect(File('${file.parent.path}/.version').readAsStringSync(), 'v1');
    expect(android.single.method, 'resolveGuest');
    expect(engine.methods, ['workspaceFiles/stat', 'workspaceFiles/stat', 'workspaceFiles/readBytes']);
    expect(engine.calls.first.$2, {'workspaceFileScopeId': 's1', 'path': _artifact.path});
    expect(engine.calls.last.$2['workspaceFileScopeId'], 's1');
    expect(engine.calls.last.$2['path'], _artifact.path);
    expect(engine.calls.last.$2['options'], {
      'range': {'offset': 0, 'length': fileWindowBytes},
    });
    expect(progress.first, 0);
    expect(progress.last, 1);

    final hit = await filesOn(engine).materialize('s1', _artifact);
    expect(hit.path, file.path);
    expect(engine.methods.where((method) => method == 'workspaceFiles/readBytes'), hasLength(1));
  });

  test('open hands the cached copy to Android, not the guest path', () async {
    mockAndroid((_) => null);
    final engine = _Engine();
    await filesOn(engine).open('s1', _artifact);

    expect([for (final call in android) call.method], ['resolveGuest', 'open']);
    final opened = (android.last.arguments as Map).cast<String, Object?>();
    expect(opened['path'], startsWith('${cache.path}/artifacts/'));
    expect(opened['name'], 'README.md');
    expect(opened['mime'], 'text/markdown');
    expect(opened['chooser'], false);
  });

  test('a path the app can read is handed over in place, without asking the engine', () async {
    final inPlace = File('${cache.path}/README.md')..writeAsStringSync('shared storage');
    mockAndroid((path) => path == _artifact.path ? inPlace.path : null);
    final engine = _Engine();

    expect((await filesOn(engine).materialize('s1', _artifact)).path, inPlace.path);
    expect(engine.calls, isEmpty);
  });

  test('only the engine answering not-found reports the file as missing', () async {
    mockAndroid((_) => null);
    final engine = _Engine(notFound: true);

    await expectLater(
      filesOn(engine).materialize('s1', _artifact),
      throwsA(isA<ArtifactError>().having((error) => error.code, 'code', 'missing')),
    );
    expect(engine.methods, ['workspaceFiles/stat']);
    expect(engine.calls.single.$2, {'workspaceFileScopeId': 's1', 'path': _artifact.path});
    expect(cache.listSync(recursive: true), isEmpty, reason: 'nothing is cached for a missing file');
  });
}
