// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0
import 'dart:async';
import 'dart:io';
import 'package:android_shell_ui/files/file_browser.dart';
import 'package:android_shell_ui/main.dart' show AndroidShellApp, ShellHome;
import 'package:android_shell_ui/engine.dart' show AndroidEngine;
import 'package:android_shell_ui/files/file_preview.dart';
import 'package:android_shell_ui/files/file_dialogs.dart';
import 'package:android_shell_ui/files/file_drag_scope.dart';
import 'package:android_shell_ui/ssh/app_session.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'dart:ui' as ui;
import 'package:flutter_test/flutter_test.dart';
import 'package:android_shell_ui/tilde_design.dart';
import 'sftp_file_operations_test.dart' show FakeFiles;
import 'ui_engine_fixture.dart';
import 'label_layout_test.dart' show capture;
import 'package:android_shell_ui/l10n/strings.dart';

class BrowserFiles extends FakeFiles {
  final closed = Completer<void>();
  final statPaths = <String>[];
  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) {
    statPaths.add(path);
    return super.stat(path, followLink: followLink);
  }

  @override
  Future<void> get done => closed.future;
  @override
  Future<void> close() async {
    if (!closed.isCompleted) closed.complete();
  }

  @override
  Future<String> absolute(String path) async => path == '.' ? '/home' : path;
}

class BrowserSession extends AppSshSession {
  BrowserSession(this.files, VoidCallback changed)
    : super(
        id: 1,
        prepared: {
          'host': {'id': 1},
          'profile': {},
        },
        platform: (_, _) async => null,
        onChanged: changed,
      );
  final BrowserFiles files;
  @override
  bool get connected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<SftpClient> openSftp() async => files;
}

class BrowserEngine extends UiEngineFixture {
  BrowserEngine(this.files);
  final BrowserFiles files;
  @override
  Future<AppSshSession> createFileConnection(
    int hostId, {
    required VoidCallback onChanged,
  }) async => BrowserSession(files, onChanged);
}

class PreviewEngine extends BrowserEngine {
  PreviewEngine(super.files);
  @override
  Future<dynamic> query(
    String method, [
    Map<String, dynamic> args = const {},
  ]) async {
    if (method == 'file.prepareDownload') {
      return {'path': '/unused', 'uri': 'preview.bin'};
    }
    if (method == 'file.finishTransfer') return null;
    return super.query(method, args);
  }
}

class RotatingSession extends BrowserSession {
  RotatingSession(BrowserFiles first, this.next) : super(first, () {});
  final BrowserFiles next;
  int opens = 0;
  @override
  Future<SftpClient> openSftp() async => opens++ == 0 ? files : next;
}

class RotatingEngine extends BrowserEngine {
  RotatingEngine(this.session) : super(session.files);
  final RotatingSession session;
  @override
  Future<AppSshSession> createFileConnection(
    int hostId, {
    required VoidCallback onChanged,
  }) async => session;
}

class DroppedSession extends BrowserSession {
  DroppedSession(BrowserFiles files, this.notify) : super(files, notify);
  final VoidCallback notify;
  bool online = true;
  @override
  bool get connected => online;
  void drop() {
    online = false;
    notify();
  }
}

class OfflineEngine extends BrowserEngine {
  OfflineEngine(super.files);
  final picker = Completer<Map<String, dynamic>>();
  @override
  Future<dynamic> query(
    String method, [
    Map<String, dynamic> args = const {},
  ]) async {
    if (method == 'file.pickUpload') return picker.future;
    return super.query(method, args);
  }

  late DroppedSession session;
  int attempts = 0;
  @override
  Future<AppSshSession> createFileConnection(
    int hostId, {
    required VoidCallback onChanged,
  }) async {
    if (++attempts == 2) throw StateError('offline');
    return session = DroppedSession(files, onChanged);
  }
}

class ConflictFiles extends BrowserFiles {
  @override
  Future<void> link(String target, String path) async {
    nodes[path] = SftpFileAttrs(mode: SftpFileMode.value(0xa000));
  }
}

class UploadEngine extends BrowserEngine {
  UploadEngine(super.files, this.path);
  final String path;
  @override
  Future<dynamic> query(
    String method, [
    Map<String, dynamic> args = const {},
  ]) async {
    if (method == 'file.pickUpload') return {'path': path, 'name': 'old.txt'};
    return super.query(method, args);
  }
}

class InterruptedUploadFiles extends ConflictFiles {
  bool disconnected = false;
  @override
  bool get isClosed => disconnected;

  @override
  Future<void> link(String target, String path) async {
    disconnected = true;
    throw SftpAbortError('disconnected');
  }
}

class StaleUploadFiles extends InterruptedUploadFiles {
  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (path.endsWith('/old.txt')) {
      disconnected = true;
      throw SftpAbortError('disconnected before write');
    }
    return super.stat(path, followLink: followLink);
  }
}

class CheckedDirectoryFiles extends ConflictFiles {
  @override
  Future<List<SftpName>> listdir(String path) async {
    await stat(path);
    return super.listdir(path);
  }
}

class InterruptedSession extends BrowserSession {
  InterruptedSession(this.first, VoidCallback changed) : super(first, changed);
  final InterruptedUploadFiles first;
  @override
  bool get connected => !first.disconnected;
}

class RecoveringUploadEngine extends UploadEngine {
  RecoveringUploadEngine(
    this.first,
    this.replacement,
    String path, {
    required this.keepSsh,
  }) : super(first, path);
  final InterruptedUploadFiles first;
  final BrowserFiles replacement;
  final bool keepSsh;
  int connections = 0;
  @override
  Future<AppSshSession> createFileConnection(
    int hostId, {
    required VoidCallback onChanged,
  }) async {
    connections++;
    if (connections == 1 && !keepSsh) {
      return InterruptedSession(first, onChanged);
    }
    return BrowserSession(connections == 1 ? first : replacement, onChanged);
  }
}

void main() {
  setUpAll(() async {
    for (final (family, path) in [
      ('Pretendard', 'assets/fonts/Pretendard-Regular.ttf'),
      ('D2Coding', 'assets/fonts/D2Coding-Regular.ttf'),
      ('MaterialIcons', 'fonts/MaterialIcons-Regular.otf'),
    ]) {
      await (FontLoader(family)..addFont(rootBundle.load(path))).load();
    }
  });
  late BrowserFiles files;
  Future<void> show(
    WidgetTester tester, {
    ThemeData? theme,
    TransitionBuilder? builder,
    bool emptyDestination = false,
    ValueChanged<FilePreview>? onPreview,
  }) async {
    files = BrowserFiles()
      ..nodes.addAll({
        '/home': SftpFileAttrs(mode: SftpFileMode.value(0x4000)),
        '/home/old.txt': SftpFileAttrs(size: 10),
        if (emptyDestination)
          '/home/empty': SftpFileAttrs(mode: SftpFileMode.value(0x4000)),
      });
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: builder,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('ko'),
        home: FileBrowserPage(
          engine: onPreview == null
              ? BrowserEngine(files)
              : PreviewEngine(files),
          onPreview: onPreview,
          host: const {'id': 1, 'nickname': 'test'},
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Windows path and search are quiet until hovered or focused',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final theme = tildeTheme(Brightness.dark, UiEngineFixture());
      await show(tester, theme: theme);
      final path = find.byKey(const ValueKey('file-path-field'));
      final sample = tester.getRect(path).topRight + const Offset(-140, 10);
      Future<Color> pathColor() async {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        final (bytes, imageWidth) = (await tester.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          final width = image.width;
          image.dispose();
          return (bytes, width);
        }))!;
        final offset = (sample.dy.floor() * imageWidth + sample.dx.floor()) * 4;
        final color = Color.fromARGB(
          bytes.getUint8(offset + 3),
          bytes.getUint8(offset),
          bytes.getUint8(offset + 1),
          bytes.getUint8(offset + 2),
        );
        return color;
      }

      expect(await pathColor(), theme.colorScheme.surfaceContainerHigh);
      await capture(tester, 'windows-path-idle');
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(sample);
      await tester.pumpAndSettle();
      expect(await pathColor(), theme.colorScheme.surfaceContainerHighest);
      await capture(tester, 'windows-path-hover');
      await tester.tapAt(sample);
      await tester.pumpAndSettle();
      final address = find.widgetWithText(TextField, '원격 폴더 경로');
      final input = tester.widget<InputDecorator>(
        find.descendant(of: address, matching: find.byType(InputDecorator)),
      );
      expect(input.isFocused, isTrue);
      expect(
        input.decoration.focusedBorder!.borderSide.color,
        theme.colorScheme.primary,
      );
      expect(input.decoration.focusedBorder!.borderSide.width, 2);
      await capture(tester, 'windows-path-edit');
      final search = find.widgetWithText(TextField, '현재 폴더에서 찾기');
      final searchInput = tester.widget<InputDecorator>(
        find.descendant(of: search, matching: find.byType(InputDecorator)),
      );
      expect(searchInput.decoration.enabledBorder!.borderSide, BorderSide.none);
      expect(
        searchInput.decoration.focusedBorder!.borderSide.color,
        theme.colorScheme.primary,
      );
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  Future<void> action(WidgetTester tester, String label) async {
    await tester.tap(find.byTooltip('old.txt 작업'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(label).last);
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'touch long press starts selection and tapping another row extends it',
    (t) async {
      await show(t, emptyDestination: true);
      await t.longPress(find.text('old.txt'));
      await t.pumpAndSettle();
      expect(find.widgetWithText(TextButton, '이동'), findsOneWidget);
      expect(find.byTooltip('선택 해제'), findsOneWidget);
      await t.tap(find.text('empty'));
      await t.pumpAndSettle();
      expect(find.textContaining('2개 선택'), findsOneWidget);
      expect(find.byTooltip('old.txt 작업'), findsNothing);
      await t.tap(find.byTooltip('선택 해제'));
      await t.pumpAndSettle();
      await action(t, '잘라내기');
      expect(find.text('여기에 붙여넣기'), findsOneWidget);
    },
  );

  testWidgets('system back unwinds selection, search and folder history', (
    t,
  ) async {
    await show(t, emptyDestination: true);
    await t.tap(find.text('empty'));
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('old.txt'), findsOneWidget);
    await t.tap(find.byTooltip('현재 폴더에서 찾기'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'old');
    await t.longPress(find.text('old.txt'));
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byTooltip('선택 해제'), findsNothing);
    expect(find.byType(TextField), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('empty'), findsOneWidget);
  });

  testWidgets('preview download retains its original remote folder', (t) async {
    late FilePreview preview;
    await show(
      t,
      emptyDestination: true,
      onPreview: (value) => preview = value,
    );
    files.nodes['/home/empty/old.txt'] = SftpFileAttrs(size: 25);
    await t.tap(find.text('old.txt'));
    await t.pumpAndSettle();
    await t.tap(find.text('empty'));
    await t.pumpAndSettle();
    expect(find.text('old.txt'), findsOneWidget);
    files.statPaths.clear();
    preview.onDownload!();
    await t.pumpAndSettle();
    expect(files.statPaths, ['/home/old.txt']);
  });

  testWidgets('folder download announces success and opens saved location', (
    t,
  ) async {
    final directory = Directory.systemTemp.createTempSync('saved-folder-');
    addTearDown(() => directory.deleteSync(recursive: true));
    String? revealed;
    await show(
      t,
      emptyDestination: true,
      builder: (_, child) => FileDragScope(
        dragBuilder: (child, _, _) => child,
        dropBuilder: (child, _) => child,
        chooseDirectory: () async => directory.path,
        revealFolder: (path) async {
          revealed = path;
        },
        child: child!,
      ),
    );
    await t.longPress(find.text('empty'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(TextButton, '다운로드'));
    for (var i = 0; i < 50 && find.byType(SnackBar).evaluate().isEmpty; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await t.pump();
    }
    await t.pump(const Duration(milliseconds: 400));
    expect(Directory('${directory.path}/empty').existsSync(), isTrue);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.textContaining('empty'),
      ),
      findsOneWidget,
    );
    await t.tap(find.text('폴더 열기'));
    await t.pump();
    expect(revealed, directory.path);
  });

  testWidgets('cut file can be pasted by touch into an empty folder', (
    tester,
  ) async {
    String? clipboard;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = call.arguments['text'] as String;
      }
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await show(tester, emptyDestination: true);
    await action(tester, '잘라내기');
    await tester.tap(find.text('empty'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('여기에 붙여넣기'));
    await tester.pumpAndSettle();
    expect(files.nodes, contains('/home/empty/old.txt'));
    expect(files.nodes, isNot(contains('/home/old.txt')));
  });

  testWidgets(
    'first Ctrl+V reads the Windows file clipboard on demand',
    (tester) async {
      var reads = 0;
      await show(
        tester,
        builder: (_, child) => FileDragScope(
          dragBuilder: (child, _, _) => child,
          dropBuilder: (child, _) => child,
          readLocalFiles: () async {
            reads++;
            return [];
          },
          child: child!,
        ),
      );
      expect(reads, 0);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(reads, 1);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'app reauthentication while the Android document picker is open preserves the live file route',
    (t) async {
      final files = BrowserFiles()
        ..nodes['/home/report.txt'] = SftpFileAttrs(size: 2);
      final engine = BrowserEngine(files);
      var unlocked = true;
      final picker = Completer<Object?>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(AndroidEngine.channel, (call) async {
        if (call.method == 'snapshot') {
          return {'ready': unlocked, 'authenticated': unlocked};
        }
        if (call.method == 'file.pickUpload') return picker.future;
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(AndroidEngine.channel, null),
      );
      await t.pumpWidget(AndroidShellApp(engine: engine));
      await t.pumpAndSettle();
      Navigator.of(t.element(find.byType(ShellHome))).push(
        MaterialPageRoute<void>(
          builder: (_) => FileBrowserPage(
            engine: engine,
            host: const {'id': 1, 'nickname': 'test'},
          ),
        ),
      );
      await t.pumpAndSettle();
      final page = t.state(find.byType(FileBrowserPage));
      await t.tap(find.byIcon(Icons.upload_outlined));
      await t.pump();
      unlocked = false;
      await engine.refresh();
      await t.pumpAndSettle();
      expect(find.text('report.txt'), findsNothing);
      expect(page.mounted, isTrue);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(page.mounted, isTrue);
      unlocked = true;
      await engine.refresh();
      picker.complete(null);
      await t.pumpAndSettle();
      expect(t.state(find.byType(FileBrowserPage)), same(page));
      expect(find.text('report.txt'), findsOneWidget);
      // Home/screen lock after the picker result has already returned.
      unlocked = false;
      await engine.refresh();
      await t.pumpAndSettle();
      expect(find.text('report.txt'), findsNothing);
      expect(page.mounted, isTrue);
      await t.binding.handlePopRoute();
      unlocked = true;
      await engine.refresh();
      await t.pumpAndSettle();
      expect(t.state(find.byType(FileBrowserPage)), same(page));
    },
  );

  for (final failsAgain in [false, true]) {
    testWidgets(
      'stale first upload lookup recovers once (failsAgain=$failsAgain)',
      (t) async {
        final temp = Directory.systemTemp.createTempSync('tilde-stale-');
        addTearDown(() => temp.deleteSync(recursive: true));
        final link = Link('${temp.path}/source')..createSync('target');
        final dir = SftpFileAttrs(mode: SftpFileMode.value(0x4000));
        final replacement = (failsAgain ? StaleUploadFiles() : ConflictFiles())
          ..nodes['/home'] = dir;
        final engine = RecoveringUploadEngine(
          StaleUploadFiles(),
          replacement,
          link.path,
          keepSsh: false,
        );
        await t.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('ko'),
            home: FileBrowserPage(
              engine: engine,
              host: const {'id': 1, 'nickname': 'test'},
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.byTooltip('업로드'));
        for (var i = 0; i < 80; i++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await t.pump();
          if (replacement.nodes.containsKey('/home/old.txt') ||
              find.text('재연결 후 재시도').evaluate().isNotEmpty) {
            break;
          }
        }
        await t.pumpAndSettle();
        expect(engine.connections, 2);
        expect(replacement.nodes.containsKey('/home/old.txt'), !failsAgain);
        if (failsAgain) expect(find.text('재연결 후 재시도'), findsOneWidget);
      },
    );
  }

  for (final (removed, cancel) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
      'retry reconnects and respects the upload destination (removed=$removed, cancel=$cancel)',
      (tester) async {
        final temp = Directory.systemTemp.createTempSync('tilde-retry-');
        addTearDown(() => temp.deleteSync(recursive: true));
        final link = Link('${temp.path}/old.txt')..createSync('target');
        final dir = SftpFileAttrs(mode: SftpFileMode.value(0x4000));
        final first = InterruptedUploadFiles()
          ..nodes.addAll({'/home': dir, '/home/work': dir});
        final second = CheckedDirectoryFiles()
          ..nodes.addAll({'/home': dir, if (!removed) '/home/work': dir});
        final engine = RecoveringUploadEngine(
          first,
          second,
          link.path,
          keepSsh: removed,
        );
        addTearDown(engine.dispose);
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('ko'),
            home: FileBrowserPage(
              engine: engine,
              host: const {'id': 1, 'nickname': 'test'},
            ),
          ),
        );
        Future<void> until(bool Function() ready) async {
          for (var i = 0; i < 80 && !ready(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(ready(), isTrue);
        }

        await tester.pumpAndSettle();
        await tester.tap(find.text('work'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('업로드'));
        await until(() => first.disconnected);
        await tester.pumpAndSettle();
        expect(engine.connections, 1);
        if (cancel) {
          await tester.tap(find.byTooltip('메뉴'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('다시 연결'));
          await tester.pumpAndSettle();
          expect(engine.connections, 2);
          expect(second.nodes.containsKey('/home/old.txt'), isFalse);
          expect(find.byType(RemoteFolderPicker), findsNothing);
        }
        if (cancel) {
          await tester.tap(find.byTooltip('메뉴'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('전송 목록'));
          await tester.pumpAndSettle();
        }
        await tester.tap(
          find.widgetWithText(TextButton, cancel ? '다시 시도' : '재연결 후 재시도'),
        );
        await until(() => engine.connections == 2);
        if (removed) {
          await until(
            () => find.byType(RemoteFolderPicker).evaluate().isNotEmpty,
          );
          await tester.pump(const Duration(milliseconds: 400));
          expect(second.nodes.containsKey('/home/old.txt'), isFalse);
          if (cancel) {
            await tester.tap(find.widgetWithText(TextButton, '취소'));
            await tester.pumpAndSettle();
            expect(second.nodes.containsKey('/home/old.txt'), isFalse);
            expect(find.widgetWithText(TextButton, '다시 시도'), findsOneWidget);
            await tester.pumpWidget(const SizedBox());
            return;
          }
          await tester.tap(
            find.descendant(
              of: find.byType(RemoteFolderPicker),
              matching: find.byType(FilledButton),
            ),
          );
        }
        final folder = removed ? '/home' : '/home/work';
        await until(() => second.nodes.containsKey('$folder/old.txt'));
        await tester.pumpAndSettle();
        expect(find.text('old.txt'), findsOneWidget);
        expect(
          second.nodes.keys.where((p) => p.endsWith('/old.txt')),
          hasLength(1),
        );
        expect(engine.connections, 2);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  testWidgets(
    'long press selects, multi download explains its limit and back clears selection',
    (t) async {
      await show(t);
      files.nodes['/home/next.txt'] = SftpFileAttrs(size: 22);
      await t.tap(find.byTooltip('메뉴'));
      await t.pumpAndSettle();
      await t.tap(find.text('새로고침'));
      await t.pumpAndSettle();
      await t.longPress(find.text('old.txt'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.byTooltip('old.txt 작업'), findsNothing);
      expect(
        t.widget<TextButton>(find.widgetWithText(TextButton, '다운로드')).onPressed,
        isNotNull,
      );
      await t.tap(find.text('next.txt'));
      await t.pumpAndSettle();
      expect(
        t.widget<TextButton>(find.widgetWithText(TextButton, '다운로드')).onPressed,
        isNull,
      );
      expect(find.text('이동'), findsOneWidget);
      expect(find.text('잘라내기'), findsNothing);
      await t.tap(find.text('다운로드'), warnIfMissed: false);
      await t.pumpAndSettle();
      expect(find.textContaining('하나씩 다운로드'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byTooltip('old.txt 작업'), findsOneWidget);
    },
  );

  testWidgets(
    'pointer long press anchors a file menu to its row',
    (t) async {
      await show(t);
      await t.longPress(find.text('old.txt'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.text('이름 변경'), findsWidgets);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );
  testWidgets(
    'failed folder deletion reviews the original manifest before retry',
    (t) async {
      await show(t);
      files.nodes.addAll({
        '/home/logs': SftpFileAttrs(mode: SftpFileMode.value(0x4000)),
        '/home/logs/access.log': SftpFileAttrs(size: 20),
        '/home/logs/error.log': SftpFileAttrs(size: 10),
        '/home/logs/old.log': SftpFileAttrs(size: 10),
      });
      files.denied = '/home/logs/error.log';
      await t.tap(find.byTooltip('메뉴'));
      await t.pumpAndSettle();
      await t.tap(find.text('새로고침'));
      await t.pumpAndSettle();
      await t.longPress(find.text('logs'));
      await t.pumpAndSettle();
      expect(
        t.widget<TextButton>(find.widgetWithText(TextButton, '다운로드')).onPressed,
        isNull,
      );
      await t.tap(find.text('삭제'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, '영구 삭제'));
      await t.pumpAndSettle();
      expect(files.removed, ['/home/logs/access.log']);
      files.nodes['/home/logs/today.log'] = SftpFileAttrs(size: 10);
      files.nodes.remove('/home/logs/old.log');
      files.denied = null;
      await t.tap(find.byIcon(Icons.error_outline).last);
      await t.pumpAndSettle();
      expect(find.textContaining('permission denied'), findsNothing);
      await t.tap(find.text('다시 시도'));
      await t.pumpAndSettle();
      expect(find.text('폴더 내용이 바뀌었습니다'), findsOneWidget);
      expect(find.text('새 파일'), findsOneWidget);
      expect(find.text('권한이 없어 1개를 지우지 못했습니다.'), findsOneWidget);
      expect(find.text('권한 없음'), findsOneWidget);
      expect(files.removed, ['/home/logs/access.log']);
      await t.tap(find.text('그만두기'));
      await t.pumpAndSettle();
      expect(files.removed, ['/home/logs/access.log']);
      await t.tap(find.text('자세히'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, '다시 시도'));
      await t.pumpAndSettle();
      files.nodes['/home/logs/old.log'] = SftpFileAttrs(size: 10);
      await t.tap(find.text('남은 1개 다시 삭제'));
      await t.pumpAndSettle();
      expect(files.removed, ['/home/logs/access.log', '/home/logs/error.log']);
      expect(files.nodes, contains('/home/logs/today.log'));
      expect(files.nodes, contains('/home/logs'));
    },
  );

  testWidgets('mobile browser opens search in place of the path', (t) async {
    t.view.physicalSize = const Size(390, 740);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await show(t);
    expect(t.getTopLeft(find.text('old.txt')).dy, lessThan(150));
    expect(find.text('..'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await t.tap(find.byTooltip('현재 폴더에서 찾기'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'missing');
    await t.pump();
    expect(find.text('old.txt'), findsNothing);
    await t.tap(find.byIcon(Icons.close).last);
    await t.pumpAndSettle();
    expect(find.text('old.txt'), findsOneWidget);
  });

  testWidgets(
    'narrow path shows the leaf and opens ancestors and address entry',
    (t) async {
      t.view.physicalSize = const Size(360, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await show(t);
      await t.tap(find.text('/home'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('원격 폴더 경로'));
      await t.pumpAndSettle();
      const folder =
          '/home/projects/a-very-long-directory-name/subdirectory/app';
      await t.enterText(find.byType(TextField), folder);
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      final label = find.textContaining('…/');
      expect(t.widget<Text>(label).data, endsWith('/app'));
      await t.tap(label);
      await t.pumpAndSettle();
      expect(find.text(folder), findsOneWidget);
      await t.tap(find.text('/home/projects'));
      await t.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Text && widget.semanticsLabel == '/home/projects',
        ),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('returning to a filtered folder shows the restored query', (
    t,
  ) async {
    await show(t);
    files.nodes['/home/docs'] = SftpFileAttrs(mode: SftpFileMode.value(0x4000));
    await t.tap(find.byTooltip('메뉴'));
    await t.pumpAndSettle();
    await t.tap(find.text('새로고침'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('현재 폴더에서 찾기'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'docs');
    await t.pump();
    await t.tap(find.text('docs').last);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('검색 지우기'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('상위 폴더'));
    await t.pumpAndSettle();
    expect(
      t.widget<TextField>(find.byType(TextField)).controller!.text,
      'docs',
    );
    expect(find.text('old.txt'), findsNothing);
  });

  testWidgets('idle listing channel closure reloads current directory', (
    t,
  ) async {
    final first = BrowserFiles()
      ..nodes['/home/docs'] = SftpFileAttrs(mode: SftpFileMode.value(0x4000));
    final replacement = BrowserFiles()
      ..nodes['/home/docs/recovered'] = SftpFileAttrs();
    final session = RotatingSession(first, replacement);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: FileBrowserPage(
          engine: RotatingEngine(session),
          host: const {'id': 1, 'nickname': 'test'},
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('docs'));
    await t.pumpAndSettle();
    await first.close();
    await t.pumpAndSettle();
    expect(session.opens, 2);
    expect(find.text('recovered'), findsOneWidget);
  });

  testWidgets(
    'file picked offline uploads to the same folder after manual recovery',
    (t) async {
      final temporary = Directory.systemTemp.createTempSync('tilde-picked-');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final source = Link('${temporary.path}/staged')..createSync('target');
      final files = ConflictFiles()
        ..nodes['/home/docs'] = SftpFileAttrs(mode: SftpFileMode.value(0x4000));
      final engine = OfflineEngine(files);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('ko'),
          home: FileBrowserPage(
            engine: engine,
            host: const {'id': 1, 'nickname': 'test'},
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('docs'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('업로드'));
      await t.pump();
      engine.session.drop();
      await t.pumpAndSettle();
      expect(engine.attempts, 2);
      engine.picker.complete({
        'path': source.path,
        'name': 'com.application.xxxxx.apk',
      });
      await t.pumpAndSettle();
      const target = '/home/docs/com.application.xxxxx.apk';
      expect(files.nodes.containsKey(target), isFalse);
      await t.tap(find.text('다시 연결'));
      await t.pumpAndSettle();
      expect(engine.attempts, 3);
      for (var i = 0; i < 50 && !files.nodes.containsKey(target); i++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await t.pump();
      }
      await t.pumpAndSettle();
      expect(files.nodes[target]?.isSymbolicLink, isTrue);
      expect(find.text('com.application.xxxxx.apk'), findsOneWidget);
      expect(find.text('다시 연결'), findsNothing);
    },
  );

  for (final occupied in [false, true]) {
    testWidgets('keep both uses first available suffix, occupied=$occupied', (
      t,
    ) async {
      final temporary = Directory.systemTemp.createTempSync('tilde-conflict-');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final source = Link('${temporary.path}/old.txt')..createSync('target');
      final files = ConflictFiles()
        ..nodes.addAll({
          '/home': SftpFileAttrs(mode: SftpFileMode.value(0x4000)),
          '/home/old.txt': SftpFileAttrs(size: 10),
          if (occupied) '/home/old (1).txt': SftpFileAttrs(size: 15),
        });
      final engine = UploadEngine(files, source.path);
      addTearDown(engine.dispose);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('ko'),
          home: FileBrowserPage(
            engine: engine,
            host: const {'id': 1, 'nickname': 'test'},
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('업로드'));
      for (
        var i = 0;
        i < 50 &&
            find.byKey(const ValueKey('conflict-incoming')).evaluate().isEmpty;
        i++
      ) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await t.pump();
      }
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('conflict-incoming')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('conflict-incoming')));
      await t.pump();
      await t.tap(find.text('둘 다 보관'));
      final destination = '/home/old (${occupied ? 2 : 1}).txt';
      for (var i = 0; i < 50 && !files.nodes.containsKey(destination); i++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await t.pump();
      }
      await t.pumpAndSettle();
      expect(files.nodes[destination]?.isSymbolicLink, isTrue);
      expect(files.nodes['/home/old.txt']?.size, 10);
      if (occupied) expect(files.nodes['/home/old (1).txt']?.size, 15);
      expect(files.allowedOverwrite, isFalse);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      await t.pumpAndSettle();
    });
  }

  testWidgets(
    'delete cancel makes no changes; confirmed deletion refreshes listing',
    (tester) async {
      await show(tester);
      await action(tester, '삭제');
      expect(find.text('1개 항목을 영구 삭제할까요?'), findsOneWidget);
      expect(files.removed, isEmpty);
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(files.removed, isEmpty);
      await action(tester, '삭제');
      await tester.tap(find.widgetWithText(FilledButton, '영구 삭제'));
      await tester.pumpAndSettle();
      expect(files.removed, ['/home/old.txt']);
      expect(find.text('old.txt'), findsNothing);
      expect(find.text('1개 항목을 삭제했습니다.'), findsOneWidget);
    },
  );
  testWidgets(
    'rename validates and refreshes the row; new folder is available',
    (tester) async {
      await show(tester);
      await action(tester, '이름 변경');
      await tester.enterText(find.byType(TextFormField), '../escape');
      await tester.tap(find.byTooltip('이름 변경 적용'));
      await tester.pumpAndSettle();
      expect(files.nodes.containsKey('/home/old.txt'), isTrue);
      expect(find.textContaining('경로 구분자'), findsOneWidget);
      await tester.enterText(find.byType(TextFormField), '새 이름.txt');
      await tester.tap(find.byTooltip('이름 변경 적용'));
      await tester.pumpAndSettle();
      expect(find.text('새 이름.txt'), findsOneWidget);
      expect(files.allowedOverwrite, isFalse);
      if (find.byTooltip('선택 해제').evaluate().isNotEmpty) {
        await tester.tap(find.byTooltip('선택 해제'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byTooltip('만들기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('새 폴더'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '새 폴더');
      await tester.tap(find.text('만들기'));
      await tester.pumpAndSettle();
      expect(files.nodes['/home/새 폴더']?.isDirectory, isTrue);
      expect(find.text('새 폴더'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('rename collision reports an error and keeps both files', (
    tester,
  ) async {
    await show(tester);
    files.nodes['/home/taken'] = SftpFileAttrs();
    await action(tester, '이름 변경');
    await tester.enterText(find.byType(TextFormField), 'taken');
    await tester.tap(find.byTooltip('이름 변경 적용'));
    await tester.pumpAndSettle();
    expect(files.nodes.keys, containsAll(['/home/old.txt', '/home/taken']));
    expect(find.textContaining('같은 이름의'), findsWidgets);
  });
}
