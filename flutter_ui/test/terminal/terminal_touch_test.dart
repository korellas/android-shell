// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0

import 'package:android_shell_ui/terminal/terminal_input.dart';
import 'package:android_shell_ui/terminal/terminal_pane.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm2/xterm.dart';
import 'package:android_shell_ui/l10n/strings.dart';

void main() {
  late Terminal terminal;
  late TerminalController controller;
  late TerminalInputController input;
  late List<String> output;

  setUp(() {
    output = [];
    terminal = Terminal(onOutput: output.add);
    controller = TerminalController();
    input = TerminalInputController(terminal: terminal);
  });
  tearDown(() {
    input.dispose();
    controller.dispose();
  });

  Future<void> mount(
    WidgetTester tester, {
    bool enabled = true,
    ValueChanged<String>? onOpenUrl,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('ko'),
        home: Scaffold(
          body: TerminalPane(
            terminal: terminal,
            controller: controller,
            input: input,
            enabled: enabled,
            onOpenUrl: onOpenUrl,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'output search finds wide text across a soft wrap without sending input or resizing',
    (t) async {
      await mount(t);
      final size = (terminal.viewWidth, terminal.viewHeight);
      final pane = t.state<TerminalPaneState>(find.byType(TerminalPane));
      final before = t.getSize(find.byType(TerminalView));
      terminal.write('x' * (terminal.viewWidth - 2));
      terminal.write('한글\r\n한글\r\n');
      terminal.write('more output\r\n' * 100);
      await t.pumpAndSettle();
      final view = t.state<TerminalViewState>(find.byType(TerminalView));
      final position = view.scrollableState!.position;
      final original = position.maxScrollExtent / 2;
      position.jumpTo(original);
      await t.pump();
      pane.openSearch();
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), '한글');
      await t.pump(const Duration(milliseconds: 180));
      expect(find.text('1/2'), findsOneWidget);
      expect(position.pixels, lessThan(original));
      expect(controller.highlights, hasLength(1));
      final range = controller.searchHighlights.first.rangeFor(
        terminal.buffer,
      )!;
      expect(range.begin.y, lessThan(range.end.y));
      await t.tap(find.byTooltip('다음 검색 결과'));
      await t.pump();
      expect(find.text('2/2'), findsOneWidget);
      expect(t.getSize(find.byType(TerminalView)), before);
      expect((terminal.viewWidth, terminal.viewHeight), size);
      await t.tap(find.byTooltip('닫기'));
      await t.pumpAndSettle();
      expect(controller.searchHighlights, isEmpty);
      expect(position.pixels, closeTo(original, 0.01));
      expect(controller.highlights, isEmpty);
      expect(output, isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('long press pastes clipboard text into the terminal', (
    tester,
  ) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': 'pasted text'};
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await mount(tester);
    terminal.write('existing output');
    await tester.pumpAndSettle();
    await tester.longPressAt(
      tester.getTopLeft(find.byType(TerminalView)) + const Offset(30, 10),
    );
    await tester.pumpAndSettle();
    expect(find.text('붙여넣기'), findsOneWidget);
    await tester.tap(find.text('붙여넣기'));
    await tester.pumpAndSettle();
    expect(output.join(), 'pasted text');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('touch swipes send all arrow directions and stop on release', (
    tester,
  ) async {
    await mount(tester);
    final center = tester.getCenter(find.byType(TerminalView));
    for (final (delta, sequence) in [
      (const Offset(-72, 0), '\x1b[D'),
      (const Offset(72, 0), '\x1b[C'),
      (const Offset(0, -72), '\x1b[A'),
      (const Offset(0, 72), '\x1b[B'),
    ]) {
      output.clear();
      await tester.dragFrom(center, delta);
      await tester.pumpAndSettle();
      expect(output, isNotEmpty);
      expect(output.every((byte) => byte == sequence), isTrue);
      final count = output.length;
      await tester.pump(const Duration(seconds: 1));
      expect(output.length, count);
    }
  });

  testWidgets('tap moves along current line but ignores another row', (
    tester,
  ) async {
    await mount(tester);
    terminal.write('hello');
    await tester.pumpAndSettle();
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    await tester.tapAt(
      render.localToGlobal(
        render.getOffset(const CellOffset(2, 0)) +
            render.cellSize.center(Offset.zero),
      ),
    );
    expect(output.join(), '\x1b[D\x1b[D\x1b[D');
    output.clear();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tapAt(
      render.localToGlobal(
        render.getOffset(const CellOffset(2, 2)) +
            render.cellSize.center(Offset.zero),
      ),
    );
    expect(output, isEmpty);
  });

  testWidgets('tap counts wide Hangul characters as single cursor steps', (
    tester,
  ) async {
    await mount(tester);
    terminal.write('가나ab');
    await tester.pumpAndSettle();
    final render = tester
        .state<TerminalViewState>(find.byType(TerminalView))
        .renderTerminal;
    await tester.tapAt(
      render.localToGlobal(
        render.getOffset(const CellOffset(2, 0)) +
            render.cellSize.center(Offset.zero),
      ),
    );
    expect(output.join(), '\x1b[D\x1b[D\x1b[D');
  });

  for (final kind in ['http', 'osc', 'domain']) {
    testWidgets('long press offers web before copy ($kind)', (tester) async {
      final opened = <String>[];
      await mount(tester, onOpenUrl: opened.add);
      terminal.write(switch (kind) {
        'osc' => '\x1b]8;;https://example.test/path\x07Website\x1b]8;;\x07',
        'domain' => 'example.test/path',
        _ => 'https://example.test/path',
      });
      await tester.pumpAndSettle();
      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      final point = render.localToGlobal(
        render.getOffset(const CellOffset(3, 0)) +
            render.cellSize.center(Offset.zero),
      );
      await tester.tapAt(point);
      expect(opened, isEmpty);
      await tester.longPressAt(point);
      await tester.pumpAndSettle();
      expect(find.text('웹으로 열기'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('웹으로 열기')).dx,
        lessThan(tester.getTopLeft(find.text('복사')).dx),
      );
      await tester.tap(find.text('웹으로 열기'));
      await tester.pumpAndSettle();
      expect(opened, ['https://example.test/path']);
      expect(find.text('웹으로 열기'), findsNothing);
    });
  }

  testWidgets('blank long press offers direct paste without selecting text', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.getData') return {'text': 'pasted'};
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await mount(tester);
    await tester.longPress(find.byType(TerminalView));
    await tester.pumpAndSettle();
    expect(find.text('붙여넣기'), findsOneWidget);
    expect(find.text('복사'), findsNothing);
    await tester.tap(find.text('붙여넣기'));
    await tester.pumpAndSettle();
    expect(output.join(), 'pasted');
    expect(find.text('붙여넣기'), findsNothing);
  });

  testWidgets('cursor swipe magnifies the actual cursor until release', (
    tester,
  ) async {
    await mount(tester);
    terminal.write('cursor');
    await tester.pumpAndSettle();
    final drag = await tester.startGesture(
      tester.getCenter(find.byType(TerminalView)),
    );
    await drag.moveBy(const Offset(72, 0));
    await tester.pumpAndSettle();
    expect(find.byType(RawMagnifier), findsOneWidget);
    final view = tester.state<TerminalViewState>(find.byType(TerminalView));
    Offset focalPoint() =>
        tester.getCenter(find.byType(RawMagnifier)) +
        tester.widget<RawMagnifier>(find.byType(RawMagnifier)).focalPointOffset;
    expect(
      (focalPoint() - view.globalCursorRect.center).distance,
      lessThan(.01),
    );
    terminal.write('\x1b[3;8H');
    await tester.pumpAndSettle();
    expect(
      (focalPoint() - view.globalCursorRect.center).distance,
      lessThan(.01),
    );
    await drag.up();
    await tester.pumpAndSettle();
    expect(find.byType(RawMagnifier), findsNothing);
  });

  testWidgets('restored direction buttons send negotiated arrow sequences', (
    tester,
  ) async {
    await mount(tester);
    expect(find.byTooltip('Left'), findsNothing);
    expect(find.byTooltip('Right'), findsNothing);
    for (final direction in ['위로', '아래로']) {
      await tester.tap(find.byTooltip(direction));
    }
    expect(output.join(), '\x1b[A\x1b[B');
    output.clear();
    terminal.write('\x1b[?1h');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('위로'));
    expect(output.single, '\x1bOA');
    output.clear();
    final hold = await tester.startGesture(
      tester.getCenter(find.byTooltip('아래로')),
    );
    await tester.pump(const Duration(milliseconds: 450));
    expect(output.length, greaterThan(1));
    expect(output.every((s) => s == '\x1bOB'), true);
    await hold.up();
    final count = output.length;
    await tester.pump(const Duration(seconds: 1));
    expect(output.length, count);
  });

  testWidgets(
    'cancel disable and a second finger dismiss cursor magnification',
    (tester) async {
      await mount(tester);
      final center = tester.getCenter(find.byType(TerminalView));
      final drag = await tester.startGesture(center);
      await drag.moveBy(const Offset(72, 0));
      await tester.pumpAndSettle();
      expect(find.byType(RawMagnifier), findsOneWidget);
      final second = await tester.startGesture(
        center + const Offset(0, 30),
        pointer: 2,
      );
      await tester.pumpAndSettle();
      expect(find.byType(RawMagnifier), findsNothing);
      await second.up();
      await drag.cancel();
      final next = await tester.startGesture(center);
      await next.moveBy(const Offset(0, 72));
      await tester.pumpAndSettle();
      expect(find.byType(RawMagnifier), findsOneWidget);
      await mount(tester, enabled: false);
      expect(find.byType(RawMagnifier), findsNothing);
      await next.cancel();
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('symbols and restored arrows repeat after a delay', (
    tester,
  ) async {
    await mount(tester);
    expect(find.text('Alt'), findsNothing);
    expect(find.byTooltip('위로'), findsOneWidget);
    await tester.tap(find.text('/'));
    await tester.tap(find.text(':'));
    expect(output.join(), '/:');
    output.clear();
    final hold = await tester.startGesture(tester.getCenter(find.text('/')));
    await tester.pump(const Duration(milliseconds: 399));
    expect(output.length, lessThanOrEqualTo(1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(output, isNotEmpty);
    final count = output.length;
    await tester.pump(const Duration(milliseconds: 50));
    expect(output.length, count + 1);
    await hold.up();
    await tester.pump(const Duration(seconds: 1));
    expect(output.length, count + 1);
  });

  testWidgets('cancel disable and disposal stop key repeat', (tester) async {
    await mount(tester);
    final hold = await tester.startGesture(tester.getCenter(find.text('Tab')));
    await tester.pump(const Duration(milliseconds: 450));
    expect(output, isNotEmpty);
    await hold.cancel();
    final count = output.length;
    await tester.pump(const Duration(seconds: 1));
    expect(output.length, count);
    final next = await tester.startGesture(tester.getCenter(find.text('Tab')));
    await tester.pump(const Duration(milliseconds: 450));
    await mount(tester, enabled: false);
    final disabledCount = output.length;
    await tester.pump(const Duration(seconds: 1));
    expect(output.length, disabledCount);
    await next.up();
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('two fingers scroll history without emitting arrows or a menu', (
    tester,
  ) async {
    await mount(tester);
    terminal.write(List.generate(100, (i) => 'line $i\r\n').join());
    await tester.pumpAndSettle();
    final view = tester.state<TerminalViewState>(find.byType(TerminalView));
    final position = view.scrollableState!.position;
    final before = position.pixels;
    final point = tester.getCenter(find.byType(TerminalView));
    final first = await tester.startGesture(point);
    final second = await tester.startGesture(
      point + const Offset(30, 0),
      pointer: 2,
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('붙여넣기'), findsNothing);
    await first.up();
    await second.up();
    final drag = await tester.startGesture(point);
    final dragSecond = await tester.startGesture(
      point + const Offset(30, 0),
      pointer: 2,
    );
    await drag.moveBy(const Offset(0, 120));
    await dragSecond.moveBy(const Offset(0, 120));
    await drag.up();
    await dragSecond.up();
    await tester.pumpAndSettle();
    expect(position.pixels, lessThan(before));
    expect(output, isEmpty);
  });

  testWidgets('scrolling keycaps cancels repeats and Ctrl never repeats', (
    tester,
  ) async {
    await mount(tester);
    final hold = await tester.startGesture(tester.getCenter(find.text('/')));
    await hold.moveBy(const Offset(-100, 0));
    await tester.pump(const Duration(seconds: 1));
    await hold.up();
    expect(output, isEmpty);
    final ctrl = await tester.startGesture(tester.getCenter(find.text('Ctrl')));
    await tester.pump(const Duration(seconds: 1));
    await ctrl.up();
    await tester.pump();
    expect(input.ctrl, isTrue);
    expect(output, isEmpty);
  });

  testWidgets('mouse tracking taps emit one click and no arrows', (
    tester,
  ) async {
    await mount(tester);
    terminal.write('\x1b[?1000h\x1b[?1006h');
    await tester.tap(find.byType(TerminalView));
    expect(output.join(), contains('M'));
    expect(output.join(), contains('m'));
    expect(output.join(), isNot(contains('\x1b[D')));
  });
}
