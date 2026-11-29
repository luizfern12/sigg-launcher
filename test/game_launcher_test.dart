import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sigg_launcher/screens/home/widgets/mock_games.dart';
import 'package:sigg_launcher/services/game_launcher.dart';
import 'package:sigg_launcher/services/game_run_state.dart';
import 'package:sigg_launcher/services/window_service.dart';

class FakeProcess implements Process {
  FakeProcess({required this.exit, Stream<List<int>>? stdout, Stream<List<int>>? stderr, this.pidValue = 1})
      : _stdout = stdout ?? const Stream.empty(),
        _stderr = stderr ?? const Stream.empty();
  final Future<int> exit;
  final Stream<List<int>> _stdout;
  final Stream<List<int>> _stderr;
  final int pidValue;
  @override
  Future<int> get exitCode => exit;
  @override
  Stream<List<int>> get stdout => _stdout;
  @override
  Stream<List<int>> get stderr => _stderr;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
  @override
  int get pid => pidValue;
  @override
  IOSink get stdin => throw UnimplementedError();
}

GameEntry _game(String exe) => GameEntry(
      'T', '', '', Icons.games, Colors.black, executable: exe);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() { GameLauncher.stopBgm = () async {}; GameRunState.instance.debugReset(); });
  tearDown(() { GameLauncher.resetForTests(); GameRunState.instance.debugReset(); });

  Future<void> pump(WidgetTester tester, Future<void> Function(BuildContext) fn) async {
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) { ctx = c; return const SizedBox(); }))));
    await tester.runAsync(() => fn(ctx));
    await tester.pump();
  }

  testWidgets('success: hide,start,exit,show once', (tester) async {
    final calls = <String>[];
    GameLauncher.hideWindow = () async { calls.add('hide'); return const HideResult(parked:true,minimized:true,minimizeSupported:true,failure:HideFailure.none); };
    GameLauncher.showWindow = () async { calls.add('show'); return const ShowResult(restored:true,activated:true); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async { calls.add('start'); return FakeProcess(exit: Future<int>.value(0)); };
    await pump(tester, (ctx) => GameLauncher.launch(ctx, _game('/bin/true')));
    expect(calls, ['hide','start','show']);
    expect(GameRunState.instance.running, isFalse);
  });

  testWidgets('not-parked: proceeds with warning, still shows', (tester) async {
    final calls = <String>[];
    GameLauncher.hideWindow = () async => const HideResult(parked:false,minimized:false,minimizeSupported:true,failure:HideFailure.notParked,errorCode:'not-parked');
    GameLauncher.showWindow = () async { calls.add('show'); return const ShowResult(restored:true,activated:true); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async { calls.add('start'); return FakeProcess(exit: Future.value(0)); };
    await pump(tester, (ctx) => GameLauncher.launch(ctx, _game('/bin/true')));
    expect(calls, ['start','show']);
  });

  testWidgets('minimize-failed: proceeds with warning, still shows', (tester) async {
    final calls = <String>[];
    GameLauncher.hideWindow = () async => const HideResult(parked:false,minimized:false,minimizeSupported:true,failure:HideFailure.minimizeFailed,errorCode:'minimize-failed');
    GameLauncher.showWindow = () async { calls.add('show'); return const ShowResult(restored:true,activated:true); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async { calls.add('start'); return FakeProcess(exit: Future.value(0)); };
    await pump(tester, (ctx) => GameLauncher.launch(ctx, _game('/bin/true')));
    expect(calls, ['start','show']);
  });

  testWidgets('restore-unconfirmed warning from show is logged, no retry loop', (tester) async {
    var showCalls = 0;
    GameLauncher.hideWindow = () async => const HideResult(parked:true,minimized:true,minimizeSupported:true,failure:HideFailure.none);
    GameLauncher.showWindow = () async { showCalls++; return const ShowResult(restored:true,activated:false,warning:'timeout',errorCode:'restore-unconfirmed'); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async => FakeProcess(exit: Future.value(0));
    await pump(tester, (ctx) => GameLauncher.launch(ctx, _game('/bin/true')));
    expect(showCalls, 1);
  });

  testWidgets('child crash/nonzero exit still shows', (tester) async {
    var shown = 0;
    GameLauncher.hideWindow = () async => const HideResult(parked:true,minimized:true,minimizeSupported:true,failure:HideFailure.none);
    GameLauncher.showWindow = () async { shown++; return const ShowResult(restored:true,activated:true); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async => FakeProcess(exit: Future.value(1), stderr: Stream.value(utf8.encode('boom')));
    await pump(tester, (ctx) => GameLauncher.launch(ctx, _game('/bin/true')));
    expect(shown, 1);
  });

  testWidgets('spawn failure ProcessException still shows once', (tester) async {
    var shown = 0;
    GameLauncher.hideWindow = () async => const HideResult(parked:true,minimized:true,minimizeSupported:true,failure:HideFailure.none);
    GameLauncher.showWindow = () async { shown++; return const ShowResult(restored:true,activated:true); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async { throw const ProcessException('sh', ['-c','bad']); };
    await pump(tester, (ctx) => GameLauncher.launch(ctx, _game('/bin/bad')));
    expect(shown, 1);
    expect(GameRunState.instance.running, isFalse);
  });

  testWidgets('show throws/fails once then retries after 500ms', (tester) async {
    final calls = <String>[];
    GameLauncher.hideWindow = () async => const HideResult(parked:true,minimized:true,minimizeSupported:true,failure:HideFailure.none);
    var showN = 0;
    GameLauncher.showWindow = () async {
      showN++; calls.add('show$showN');
      if (showN == 1) return const ShowResult(restored:false,activated:false,errorCode:'boom',errorMessage:'x');
      return const ShowResult(restored:true,activated:true);
    };
    GameLauncher.delay = (d) async { calls.add('delay:${d.inMilliseconds}'); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async => FakeProcess(exit: Future.value(0));
    await pump(tester, (ctx) => GameLauncher.launch(ctx, _game('/bin/true')));
    expect(calls, ['show1','delay:500','show2']);
  });

  testWidgets('second launch while running is rejected', (tester) async {
    final calls = <String>[];
    final exit = Completer<int>();
    GameLauncher.hideWindow = () async { calls.add('hide'); return const HideResult(parked:true,minimized:true,minimizeSupported:true,failure:HideFailure.none); };
    GameLauncher.showWindow = () async { calls.add('show'); return const ShowResult(restored:true,activated:true); };
    GameLauncher.processStarter = (e,a,{workingDirectory,environment}) async { calls.add('start'); return FakeProcess(exit: exit.future); };
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) { ctx = c; return const SizedBox(); }))));
    final first = GameLauncher.launch(ctx, _game('/bin/one'));
    await tester.runAsync(() async { await Future<void>.delayed(Duration.zero); });
    await GameLauncher.launch(ctx, _game('/bin/two'));
    exit.complete(0);
    await tester.runAsync(() => first);
    expect(calls.where((c) => c == 'start').length, 1);
    expect(calls.where((c) => c == 'hide').length, 1);
  });
}
