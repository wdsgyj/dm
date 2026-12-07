// Real JIT source compilation, reflection, debugger and reload regressions.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:vm_service/vm_service.dart' as vm;
import 'package:vm_service/vm_service_io.dart';
import 'package:dm/src/util.dart';
import 'package:dm/src/host.dart' show toolHost;

import 'support.dart';
import 'verify_services.dart' show Peer;

Future<void> main(List<String> arguments) async {
  final args =
      (ArgParser()
            ..addOption('dm', mandatory: true)
            ..addOption('out', mandatory: true))
          .parse(arguments);
  final dm = File(args['dm']).resolveSymbolicLinksSync();
  final out = Directory(args['out']).absolute.path;
  if (!p.isWithin(buildRoot, out) || Directory(out).existsSync())
    fail('Use a new build/ directory');
  Directory(out).createSync(recursive: true);
  final checks = <Map<String, dynamic>>[];
  final peers = <Peer>[];
  final activeLaunches = <Peer>{};
  final sandbox = File(p.join(out, 'offline.sb'))
    ..writeAsStringSync(r'''(version 1)
(allow default)
(deny network*)
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (remote ip "localhost:*"))
(deny process-exec (regex #"/(dart|dartvm|dartaotruntime|gen_snapshot[^/]*|wasm-opt)$"))
''');
  // DDS's upstream auto-start uses the public dartaotruntime shell dispatcher.
  // Permit that specific wrapper; it still execs the adjacent same dm binary.
  final wrappers = File(p.join(out, 'offline-dds.sb'))
    ..writeAsStringSync(
      sandbox.readAsStringSync().replaceFirst('|dartaotruntime', ''),
    );
  final environment = {
    'DART_SUPPRESS_ANALYTICS': 'true',
    'DART_DATA_HOME': p.join(out, 'data'),
    'PUB_CACHE': p.join(out, 'pub-cache'),
  };

  void record(String name, Object? evidence) {
    checks.add({'name': name, 'passed': true, 'evidence': evidence});
    saveJson(p.join(out, 'verification.json'), {
      'complete': false,
      'dm_sha256': hashFile(dm),
      'checks': checks,
    });
  }

  Future<Process> process(List<String> argv, {bool allowWrappers = false}) =>
      Process.start(
        '/usr/bin/sandbox-exec',
        ['-f', allowWrappers ? wrappers.path : sandbox.path, dm, ...argv],
        workingDirectory: out,
        environment: environment,
      );

  Future<String> run(
    List<String> argv, {
    int code = 0,
    String? contains,
    bool samePid = false,
  }) async {
    final child = await process(argv);
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    await child.stdin.close();
    final status = await child.exitCode.timeout(
      const Duration(seconds: 90),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -999;
      },
    );
    final text = '${await output}${await errors}';
    final passed =
        status == code &&
        (contains == null || text.contains(contains)) &&
        (!samePid || text.contains('PID=${child.pid}'));
    if (!passed) fail('JIT $argv failed ($status, expected $code):\n$text');
    record('CLI ${argv.join(' ')}', {
      'exit_code': status,
      'output': text,
      'same_pid': samePid,
    });
    return text;
  }

  File write(String name, String content) {
    final file = File(p.join(out, name))..parent.createSync(recursive: true);
    return file..writeAsStringSync(content);
  }

  Future<T> until<T>(Future<T?> Function() read, String description) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 30)) {
      final value = await read();
      if (value != null) return value;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fail('Timed out: $description');
  }

  Future<Peer> start(
    List<String> argv, {
    bool framed = false,
    bool allowWrappers = false,
  }) async {
    final peer = Peer(
      await process(argv, allowWrappers: allowWrappers),
      framed: framed,
    );
    peers.add(peer);
    return peer;
  }

  Future<Map<String, dynamic>> dapRequest(
    Peer dap,
    int id,
    String command, [
    Map<String, dynamic> values = const {},
  ]) async {
    dap.send({
      'seq': id,
      'type': 'request',
      'command': command,
      'arguments': values,
    });
    final response = await dap.wait((m) => m['request_seq'] == id);
    if (response['success'] != true) fail('DAP $command failed: $response');
    return response;
  }

  vm.VmService? service;
  try {
    final modules = Map<String, dynamic>.from(
      readJson(p.join(p.dirname(p.dirname(dm)), 'sdk.json'))['native_commands'],
    );
    final legacyModules = <String, dynamic>{
      ...modules,
      'dm_dartvm_main': {
        ...modules['dm_dartvm_main'] as Map,
        'dispatch': 'from-dart',
      },
    };
    try {
      toolHost('', legacyModules);
      fail('Accepted unsafe legacy JIT lifecycle');
    } on FormatException catch (error) {
      if (!error.message.contains('Rebuild native resources')) rethrow;
    }
    record('Reject stale native JIT resources before linking', true);
    write('pubspec.yaml', 'name: jit_fixture\nenvironment:\n  sdk: ^3.14.0\n');
    await run(['dart', 'pub', 'get', '--offline']);
    final reflection = write('bin/jit_fixture.dart', r'''import 'dart:io';
import 'dart:mirrors';
class Box { int answer = 42; }
void main() {
  if (reflect(Box()).getField(#answer).reflectee != 42) throw StateError('mirrors');
  if (const bool.fromEnvironment('dart.vm.product')) throw StateError('product JIT');
  bool enabled = false;
  assert(enabled = true);
  if (!enabled) throw StateError('asserts disabled');
  print('MIRRORS_ASSERTS_PASS PID=$pid');
}
''');
    for (final argv in [
      ['dartvm', '--enable-asserts', reflection.path],
      ['dart', '--enable-asserts', reflection.path],
      ['dart', 'run', '--enable-asserts', reflection.path],
      ['dart', 'run', '--enable-asserts', 'jit_fixture'],
    ]) {
      await run(argv, contains: 'MIRRORS_ASSERTS_PASS', samePid: true);
    }
    final kernel = p.join(out, 'reflection.dill');
    await run([
      'gen_kernel',
      '--platform=${p.dirname(p.dirname(dm))}/lib/_internal/vm_platform.dill',
      '--no-aot',
      '--enable-asserts',
      '-Ddart.vm.product=false',
      '-o',
      kernel,
      reflection.path,
    ]);
    await run(
      ['dartvm', '--enable-asserts', kernel],
      contains: 'MIRRORS_ASSERTS_PASS',
      samePid: true,
    );
    final snapshot = p.join(out, 'reflection.jit');
    await run([
      'dart',
      'compile',
      'jit-snapshot',
      '--enable-asserts',
      '-o',
      snapshot,
      reflection.path,
    ], contains: 'MIRRORS_ASSERTS_PASS');
    await run(
      ['dart', '--enable-asserts', snapshot],
      contains: 'MIRRORS_ASSERTS_PASS',
      samePid: true,
    );
    write('lib/answer.dart', 'int answer() => 42;\n');
    final child = write('child.dart', r'''import 'dart:isolate';
import 'package:jit_fixture/answer.dart';
void main(List<String> args, SendPort port) { port.send('${answer()}:${args.single}'); }
''');
    final parent = write('parent.dart', '''import 'dart:isolate';
import 'dart:io';
Future<void> main() async {
  final port = ReceivePort();
  final child = await Isolate.spawnUri(Uri.file(${jsonEncode(child.path)}), ['argument'], port.sendPort);
  final value = await port.first;
  if (value != '42:argument') throw StateError('spawnUri: \$value');
  child.kill(); port.close();
  try { await Isolate.spawnUri(Uri.file(${jsonEncode(p.join(out, 'broken.dart'))}), [], null); throw StateError('accepted invalid source'); }
  on IsolateSpawnException catch (error) { if (!error.toString().contains('broken')) rethrow; }
  print('SPAWN_SOURCE_PASS PID=\$pid');
}
''');
    write('broken.dart', 'void main() { invalid syntax here }\n');
    await run(
      ['dartvm', parent.path],
      contains: 'SPAWN_SOURCE_PASS',
      samePid: true,
    );
    await run(
      ['dart', 'run', parent.path],
      contains: 'SPAWN_SOURCE_PASS',
      samePid: true,
    );
    final parentKernel = p.join(out, 'parent.dill');
    await run([
      'dart',
      'compile',
      'kernel',
      '-Ddart.vm.product=false',
      '-o',
      parentKernel,
      parent.path,
    ]);
    await run(['dartvm', parentKernel], contains: 'SPAWN_SOURCE_PASS');
    final parentSnapshot = p.join(out, 'parent.jit');
    await run([
      'dart',
      'compile',
      'jit-snapshot',
      '-o',
      parentSnapshot,
      parent.path,
    ], contains: 'SPAWN_SOURCE_PASS');
    await run(['dartvm', parentSnapshot], contains: 'SPAWN_SOURCE_PASS');
    // The VM supports data URIs; the locked native dart CLI classifies data:
    // as a Dartdev command. Exercise it through its original dartvm entry.
    await run([
      'dartvm',
      Uri.dataFromString(
        "void main() { print('DATA_URI_PASS'); }",
        mimeType: 'application/dart',
      ).toString(),
    ], contains: 'DATA_URI_PASS');
    await run(
      ['dartvm', '--dm-invalid-vm-flag', reflection.path],
      code: 255,
      contains: 'Unrecognized flags',
    );

    final live = write('live.dart', r'''import 'dart:async';
import 'dart:developer';
import 'dart:io';
String greeting() => 'before';
Future<void> main() async {
  print('PID=$pid');
  print('SERVICE=${(await Service.getInfo()).serverUri}');
  Timer.periodic(const Duration(milliseconds: 20), (_) {
    Timeline.timeSync('R11_WORK', () { var sum = 0; for (var i = 0; i < 200000; ++i) { sum += i; } if (sum == 0) throw StateError('work'); });
    print('VALUE=${greeting()}'); // BREAKPOINT
  });
}
''');
    final info = File(p.join(out, 'service.json'));
    final peer = await start([
      'dart',
      '--enable-vm-service=0',
      '--no-dds',
      '--no-serve-devtools',
      '--pause-isolates-on-start',
      '--profiler',
      '--timeline-streams=Dart,GC,Compiler',
      '--timeline-recorder=ring',
      '--write-service-info=${info.uri}',
      live.path,
    ]);
    final uri = await until(
      () async => info.existsSync()
          ? (jsonDecode(info.readAsStringSync()) as Map)['uri'] as String?
          : null,
      'VM service address',
    );
    final address = Uri.parse(uri);
    service = await vmServiceConnectUri(
      address.replace(scheme: 'ws', path: '${address.path}ws').toString(),
    );
    final vmInfo = await service.getVM();
    final isolateId = vmInfo.isolates!.singleWhere((i) => i.name == 'main').id!;

    Future<vm.Isolate> paused(String kind) => until(() async {
      final isolate = await service!.getIsolate(isolateId);
      return isolate.pauseEvent?.kind == kind ? isolate : null;
    }, kind);

    await paused('PauseStart');
    final line =
        live.readAsLinesSync().indexWhere((l) => l.contains('// BREAKPOINT')) +
        1;
    final breakpoint = await service.addBreakpointWithScriptUri(
      isolateId,
      live.uri.toString(),
      line,
    );
    await service.resume(isolateId);
    await paused('PauseBreakpoint');
    final evaluated = await service.evaluateInFrame(
      isolateId,
      0,
      'greeting()',
    ) as vm.InstanceRef;
    if (evaluated.valueAsString != 'before')
      fail('Frame evaluation failed: $evaluated');
    record(
      'VM Service pause/start, source breakpoint, frame evaluation',
      evaluated.toJson(),
    );
    await service.removeBreakpoint(isolateId, breakpoint.id!);
    await service.resume(isolateId, step: 'Over');
    await paused('PauseBreakpoint');
    record(
      'VM Service single step',
      (await service.getStack(isolateId)).toJson(),
    );
    live.writeAsStringSync(
      live.readAsStringSync().replaceFirst("=> 'before'", "=> 'after'"),
    );
    final reload = await service.reloadSources(isolateId);
    if (reload.success != true) fail('Reload failed: ${reload.toJson()}');
    final reloaded = await service.evaluateInFrame(
      isolateId,
      0,
      'greeting()',
    ) as vm.InstanceRef;
    if (reloaded.valueAsString != 'after') fail('Reload did not change code');
    record('VM Service reloadSources changes running code', reload.toJson());
    await service.resume(isolateId);
    await until(
      () async =>
          peer.transcript.toString().contains('VALUE=after') ? true : null,
      'reloaded application output',
    );
    if (!peer.transcript.toString().contains('PID=${peer.process.pid}') ||
        !peer.transcript.toString().contains('SERVICE=http'))
      fail('JIT execv/service discovery mismatch');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final samples = await service.getCpuSamples(isolateId, 0, 1 << 62);
    if ((samples.sampleCount ?? 0) == 0) fail('No JIT CPU samples');
    final timeline = await service.getVMTimeline();
    if (!(timeline.traceEvents ?? []).any(
      (event) => event.json?['name'] == 'R11_WORK',
    ))
      fail('Application timeline events missing');
    record('JIT CPU sampling and application timeline', {
      'samples': samples.sampleCount,
      'events': timeline.traceEvents!.length,
    });
    await service.dispose();
    service = null;

    final attach = await start(['dart', 'debug-adapter'], framed: true);
    await dapRequest(attach, 1, 'initialize', {'adapterID': 'dart'});
    attach.send({
      'seq': 2,
      'type': 'request',
      'command': 'attach',
      'arguments': {'vmServiceUri': uri, 'cwd': out},
    });
    await attach.wait((m) => m['event'] == 'initialized');
    await dapRequest(attach, 3, 'configurationDone');
    final attached = await attach.wait((m) => m['request_seq'] == 2);
    if (attached['success'] != true) fail('DAP attach failed: $attached');
    record(
      'DAP attaches to the actual JIT',
      await dapRequest(attach, 4, 'threads'),
    );
    await dapRequest(attach, 5, 'disconnect', {'terminateDebuggee': false});
    await attach.stop();

    // Default launch must work with no customTool workaround. The upstream
    // adapter starts the same dm with its dart namespace, preserving VM argv.
    final launch = await start(['dart', 'debug-adapter'], framed: true);
    activeLaunches.add(launch);
    await dapRequest(launch, 1, 'initialize', {'adapterID': 'dart'});
    launch.send({
      'seq': 2,
      'type': 'request',
      'command': 'launch',
      'arguments': {
        'program': live.path,
        'cwd': out,
        'vmAdditionalArgs': ['--no-dds'],
      },
    });
    await launch.wait((m) => m['event'] == 'initialized');
    await dapRequest(launch, 3, 'setBreakpoints', {
      'source': {'path': live.path},
      'breakpoints': [
        {'line': line},
      ],
    });
    await dapRequest(launch, 4, 'configurationDone');
    final launched = await launch.wait((m) => m['request_seq'] == 2);
    if (launched['success'] != true) fail('DAP launch failed: $launched');
    final stopped = await launch.wait(
      (m) => m['event'] == 'stopped' && m['body']['reason'] == 'breakpoint',
    );
    final threadId = stopped['body']['threadId'];
    final stack = await dapRequest(launch, 5, 'stackTrace', {
      'threadId': threadId,
    });
    final frameId = stack['body']['stackFrames'][0]['id'];
    final evaluation = await dapRequest(launch, 6, 'evaluate', {
      'frameId': frameId,
      'expression': 'greeting()',
      'context': 'watch',
    });
    if (!evaluation['body']['result'].toString().contains('after'))
      fail('DAP evaluation failed');
    record('DAP default JIT launch, source stack and evaluation', evaluation);
    await dapRequest(launch, 7, 'disconnect', {'terminateDebuggee': true});
    await launch.stop();
    activeLaunches.remove(launch);
    await run([
      'dart',
      'run',
      '--enable-asserts',
      '--observe=0',
      '--no-pause-isolates-on-exit',
      '--no-dds',
      reflection.path,
      '--app-argument',
    ], contains: 'MIRRORS_ASSERTS_PASS');
    final wrapper = File(p.join(p.dirname(dm), 'dartaotruntime'))
        .readAsStringSync();
    if (!wrapper.startsWith('#!/bin/sh') ||
        !wrapper.contains('dm" dartaotruntime'))
      fail('DDS must use the SDK shell dispatcher');
    final ddsInfo = File(p.join(out, 'dds-info.json'));
    final autoDds = await start([
      'dart',
      '--enable-vm-service=0',
      '--no-serve-devtools',
      '--write-service-info=${ddsInfo.uri}',
      live.path,
    ], allowWrappers: true);
    final ddsAddress = await until(() async {
      if (autoDds.closed) fail('Default DDS failed: ${autoDds.errors}');
      return ddsInfo.existsSync()
          ? (jsonDecode(ddsInfo.readAsStringSync()) as Map)['uri'] as String?
          : null;
    }, 'default DDS service');
    final ddsUri = Uri.parse(ddsAddress);
    service = await vmServiceConnectUri(
      ddsUri.replace(scheme: 'ws', path: '${ddsUri.path}ws').toString(),
    );
    final ddsVersion = await service.callMethod(
      'getDartDevelopmentServiceVersion',
    );
    record(
      'Original automatic DDS startup through SDK dispatcher',
      ddsVersion.toJson(),
    );
    await service.dispose();
    service = null;
  } finally {
    // A failed assertion during launch must not orphan the debuggee when its
    // adapter is stopped below. Disconnect it while the protocol is still live.
    for (final launch in activeLaunches) {
      try {
        await dapRequest(launch, 9999, 'disconnect', {
          'terminateDebuggee': true,
        }).timeout(const Duration(seconds: 5));
      } catch (_) {
        /* Preserve the original assertion; stop the adapter below. */
      }
    }
    await service?.dispose();
    for (final peer in peers.reversed) {
      await peer.stop();
    }
    for (final (i, peer) in peers.indexed) {
      File(p.join(out, 'service-$i.log'))
          .writeAsStringSync('${peer.transcript}\nSTDERR\n${peer.errors}');
    }
  }
  saveJson(p.join(out, 'verification.json'), {
    'complete': true,
    'dm_sha256': hashFile(dm),
    'checks': checks,
  });
  print('DM_JIT_CAPABILITIES_PASS ${checks.length} checks');
}
