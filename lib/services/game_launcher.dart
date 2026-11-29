import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:sigg_launcher/screens/home/widgets/mock_games.dart';
import 'package:sigg_launcher/services/bgm_player.dart';
import 'package:sigg_launcher/services/game_run_state.dart';
import 'package:sigg_launcher/services/window_service.dart';

typedef ProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
});

class GameLauncher {
  static ProcessStarter processStarter = Process.start;
  static Future<HideResult> Function() hideWindow = WindowService.hide;
  static Future<ShowResult> Function() showWindow = WindowService.show;
  static Future<void> Function(Duration) delay = Future.delayed;
  static Future<void> Function() stopBgm = () => BgmPlayer.instance.stop(fade: false);

  @visibleForTesting
  static void resetForTests() {
    processStarter = Process.start;
    hideWindow = WindowService.hide;
    showWindow = WindowService.show;
    delay = Future.delayed;
    stopBgm = () => BgmPlayer.instance.stop(fade: false);
  }

  static Future<void> launch(BuildContext context, GameEntry game) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (GameRunState.instance.running) {
      debugPrint('GameLauncher.launch ignored: game already running');
      _showError(messenger, 'Um jogo já está em execução.');
      return;
    }
    final exe = game.executable;
    if (exe == null || exe.trim().isEmpty) {
      _showError(messenger, 'Nenhum executável configurado para "${game.title}".');
      return;
    }

    unawaited(stopBgm());
    final file = File(exe);
    final command = file.existsSync() ? _quote(file.absolute.path) : exe;
    final workingDirectory = file.existsSync() ? file.absolute.parent.path : null;

    var hideAttempted = false;
    var showCalled = false;
    Future<void> showOnce() async {
      if (!hideAttempted || showCalled) return;
      showCalled = true;
      var show = await showWindow();
      if (show.errorCode != null && show.warning == null) {
        debugPrint('GameLauncher.show failed code=${show.errorCode}; retrying once');
        await delay(const Duration(milliseconds: 500));
        show = await showWindow();
        if (show.errorCode != null) {
          debugPrint('GameLauncher.show retry failed code=${show.errorCode} msg=${show.errorMessage}');
        }
      } else if (show.warning != null) {
        debugPrint('GameLauncher.show warning=${show.warning}');
      }
    }

    GameRunState.instance.setRunning(true);
    try {
      HideResult hide;
      try {
        hide = await hideWindow();
        hideAttempted = true;
      } catch (e) {
        hideAttempted = true;
        debugPrint('GameLauncher.hide threw: $e');
        hide = HideResult(
          parked: false, minimized: false, minimizeSupported: false,
          failure: HideFailure.unknown, errorCode: 'hide-threw', errorMessage: '$e',
        );
      }
      final policy = hidePolicyFor(hide);
      if (hide.failure != HideFailure.none) {
        debugPrint('GameLauncher.hide failure=${hide.failure} code=${hide.errorCode} policy=$policy');
        _showError(messenger, 'Falha ao ocultar launcher (${hide.errorCode ?? hide.failure.name}); prosseguindo.');
      }
      final env = <String, String>{};
      final wayland = Platform.environment['WAYLAND_DISPLAY'];
      if (wayland != null && wayland.isNotEmpty) env['WAYLAND_DISPLAY'] = wayland;
      final xdg = Platform.environment['XDG_RUNTIME_DIR'];
      if (xdg != null && xdg.isNotEmpty) env['XDG_RUNTIME_DIR'] = xdg;
      final process = await processStarter('sh', ['-c', command],
          workingDirectory: workingDirectory,
          environment: env.isEmpty ? null : env);
      final stderr = StringBuffer();
      process.stderr.transform(utf8.decoder).listen(stderr.write);
      process.stdout.drain<void>();
      debugPrint('GameLauncher.start title="${game.title}" pid=${process.pid} cwd=${workingDirectory ?? "."} cmd=$command env=$env');
      unawaited(_reportEarlyExit(messenger, game, process, stderr));
      final code = await process.exitCode;
      final errLines = stderr.toString().split(RegExp(r'\r?\n'));
      final tail = errLines.where((l) => l.isNotEmpty).toList();
      final last = tail.length > 20 ? tail.sublist(tail.length - 20) : tail;
      debugPrint('GameLauncher.exit title="${game.title}" pid=${process.pid} code=$code cwd=${workingDirectory ?? "."} cmd=$command');
      if (last.isNotEmpty) {
        debugPrint('GameLauncher.stderr.tail title="${game.title}" pid=${process.pid}\n${last.join("\n")}');
      }
    } on ProcessException catch (e) {
      _showError(messenger, 'Não foi possível iniciar "${game.title}".\n${e.message}');
    } catch (e) {
      _showError(messenger, 'Não foi possível iniciar "${game.title}".\n$e');
    } finally {
      try {
        await showOnce();
      } finally {
        GameRunState.instance.setRunning(false);
      }
    }
  }

  static Future<void> _reportEarlyExit(
    ScaffoldMessengerState? messenger,
    GameEntry game,
    Process process,
    StringBuffer stderr,
  ) async {
    final exitCode = await process.exitCode.timeout(
      const Duration(seconds: 3),
      onTimeout: () => -1,
    );
    if (exitCode == 0 || exitCode == -1) return;
    final err = stderr.toString().trim();
    final lines = err.isEmpty ? const <String>[] : err.split(RegExp(r'\r?\n'));
    final tail = lines.length > 20 ? lines.sublist(lines.length - 20).join('\n') : err;
    final detail = tail.isEmpty ? 'código de saída $exitCode' : 'código de saída $exitCode\n$tail';
    _showError(messenger, 'Não foi possível iniciar "${game.title}".\n$detail');
  }

  static String _quote(String value) => "'${value.replaceAll("'", r"'\''")}'";

  static void _showError(ScaffoldMessengerState? messenger, String message) {
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }
}
