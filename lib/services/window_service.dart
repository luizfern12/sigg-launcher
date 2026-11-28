import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum HidePolicy { proceedWithWarning, abort }

enum HideFailure { none, notParked, minimizeFailed, noView, unavailable, unknown }

class HideResult {
  const HideResult({
    required this.parked,
    required this.minimized,
    required this.minimizeSupported,
    required this.failure,
    this.errorCode,
    this.errorMessage,
  });
  final bool parked;
  final bool minimized;
  final bool minimizeSupported;
  final HideFailure failure;
  final String? errorCode;
  final String? errorMessage;
  bool get ok => failure == HideFailure.none;
}

class ShowResult {
  const ShowResult({
    required this.restored,
    required this.activated,
    this.warning,
    this.errorCode,
    this.errorMessage,
  });
  final bool restored;
  final bool activated;
  final String? warning;
  final String? errorCode;
  final String? errorMessage;
}

/// Single named hide-failure policy for the launch flow.
HidePolicy hidePolicyFor(HideResult r) {
  switch (r.failure) {
    case HideFailure.none:
      return HidePolicy.proceedWithWarning; // proceed; no warning needed
    case HideFailure.notParked:
    case HideFailure.minimizeFailed:
      return HidePolicy.proceedWithWarning;
    case HideFailure.noView:
    case HideFailure.unavailable:
    case HideFailure.unknown:
      return HidePolicy.proceedWithWarning;
  }
}

class WindowService {
  WindowService._();

  static const String channelName = 'sigg_launcher/window';
  static MethodChannel? _override;
  static MethodChannel get _channel =>
      _override ?? const MethodChannel(channelName);

  @visibleForTesting
  static set debugChannel(MethodChannel? channel) => _override = channel;

  static Future<HideResult> hide() async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>('hide');
      final parked = result?['parked'] == true;
      final minimized = result?['minimized'] == true;
      final minimizeSupported = result?['minimize_supported'] == true;
      if (!parked) {
        debugPrint('WindowService.hide: not-parked $result');
        return HideResult(
          parked: false,
          minimized: minimized,
          minimizeSupported: minimizeSupported,
          failure: HideFailure.notParked,
          errorCode: 'not-parked',
        );
      }
      return HideResult(
        parked: parked,
        minimized: minimized,
        minimizeSupported: minimizeSupported,
        failure: HideFailure.none,
      );
    } on MissingPluginException catch (e) {
      debugPrint('WindowService.hide: unavailable ${e.message}');
      return const HideResult(
        parked: false,
        minimized: false,
        minimizeSupported: false,
        failure: HideFailure.unavailable,
        errorCode: 'missing-plugin',
      );
    } on PlatformException catch (e) {
      debugPrint('WindowService.hide: PlatformException ${e.code} ${e.message}');
      return HideResult(
        parked: false,
        minimized: false,
        minimizeSupported: false,
        failure: _hideFailureForCode(e.code),
        errorCode: e.code,
        errorMessage: e.message,
      );
    } catch (e) {
      debugPrint('WindowService.hide: unexpected $e');
      return HideResult(
        parked: false,
        minimized: false,
        minimizeSupported: false,
        failure: HideFailure.unknown,
        errorCode: 'unknown',
        errorMessage: '$e',
      );
    }
  }

  static Future<ShowResult> show() async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>('show');
      final restored = result?['restored'] == true;
      final activated = result?['activated'] == true;
      return ShowResult(restored: restored, activated: activated);
    } on MissingPluginException catch (e) {
      debugPrint('WindowService.show: unavailable ${e.message}');
      return ShowResult(
        restored: false,
        activated: false,
        errorCode: 'missing-plugin',
        errorMessage: e.message,
      );
    } on PlatformException catch (e) {
      debugPrint('WindowService.show: PlatformException ${e.code} ${e.message}');
      return ShowResult(
        restored: false,
        activated: false,
        warning: e.code == 'restore-unconfirmed' ? e.message : null,
        errorCode: e.code,
        errorMessage: e.message,
      );
    } catch (e) {
      debugPrint('WindowService.show: unexpected $e');
      return ShowResult(
        restored: false,
        activated: false,
        errorCode: 'unknown',
        errorMessage: '$e',
      );
    }
  }

  static HideFailure _hideFailureForCode(String code) {
    switch (code) {
      case 'not-parked':
        return HideFailure.notParked;
      case 'minimize-failed':
        return HideFailure.minimizeFailed;
      case 'no-view':
        return HideFailure.noView;
      default:
        return HideFailure.unknown;
    }
  }
}
