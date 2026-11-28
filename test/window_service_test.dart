import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sigg_launcher/services/window_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(WindowService.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  void answer(Object? Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler(call);
    });
  }

  setUp(calls.clear);
  tearDown(() {
    WindowService.debugChannel = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('hide reports applied when embedder parked/minimized', () async {
    answer((_) => {'parked': true, 'minimized': true, 'minimize_supported': true});
    final r = await WindowService.hide();
    expect(r.ok, isTrue);
    expect(r.parked, isTrue);
    expect(r.minimized, isTrue);
    expect(r.minimizeSupported, isTrue);
    expect(calls.single.method, 'hide');
  });

  test('hide reports notParked when frames continue', () async {
    answer((_) => {'parked': false, 'minimized': false, 'minimize_supported': true});
    final r = await WindowService.hide();
    expect(r.failure, HideFailure.notParked);
    expect(r.parked, isFalse);
  });

  test('hide maps PlatformException("not-parked")', () async {
    answer((_) => throw PlatformException(code: 'not-parked', message: 'no vsync'));
    final r = await WindowService.hide();
    expect(r.failure, HideFailure.notParked);
    expect(r.errorCode, 'not-parked');
  });

  test('hide maps PlatformException("minimize-failed")', () async {
    answer((_) => throw PlatformException(code: 'minimize-failed', message: 'ambiguous'));
    final r = await WindowService.hide();
    expect(r.failure, HideFailure.minimizeFailed);
    expect(hidePolicyFor(r), HidePolicy.proceedWithWarning);
  });

  test('hide maps PlatformException("no-view")', () async {
    answer((_) => throw PlatformException(code: 'no-view'));
    expect((await WindowService.hide()).failure, HideFailure.noView);
  });

  test('unexpected platform error is reported, not thrown', () async {
    answer((_) => throw PlatformException(code: 'boom'));
    expect((await WindowService.hide()).failure, HideFailure.unknown);
  });

  test('missing channel is unavailable, not an error', () async {
    messenger.setMockMethodCallHandler(channel, null);
    expect((await WindowService.hide()).failure, HideFailure.unavailable);
  });

  test('show accepts restored/activated map', () async {
    answer((_) => {'restored': true, 'activated': true});
    final r = await WindowService.show();
    expect(r.restored, isTrue);
    expect(r.activated, isTrue);
    expect(calls.single.method, 'show');
  });

  test('show maps restore-unconfirmed warning', () async {
    answer((_) => throw PlatformException(code: 'restore-unconfirmed', message: 'timeout'));
    final r = await WindowService.show();
    expect(r.restored, isFalse);
    expect(r.warning, 'timeout');
    expect(r.errorCode, 'restore-unconfirmed');
  });

  test('mocked channel can replace the real one', () async {
    final mock = MethodChannel('${WindowService.channelName}.test');
    final mockCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(mock, (call) async {
      mockCalls.add(call);
      return {'parked': true, 'minimized': true, 'minimize_supported': true};
    });
    WindowService.debugChannel = mock;
    expect((await WindowService.hide()).ok, isTrue);
    expect(mockCalls.single.method, 'hide');
  });
}
