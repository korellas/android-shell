// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm2/xterm.dart';

import 'terminal_input.dart';
import 'terminal_links.dart';

class TerminalInputView extends StatefulWidget {
  const TerminalInputView({
    super.key,
    required this.terminal,
    required this.controller,
    required this.input,
    this.terminalViewKey,
    this.focusNode,
    this.scrollController,
    this.padding = EdgeInsets.zero,
    this.theme = TerminalThemes.defaultTheme,
    this.textStyle = const TerminalStyle(),
    this.keyboardEnabled = true,
    this.showSoftKeyboard = true,
    this.autofocus = true,
    this.autoResize = true,
    this.onKeyEvent,
    this.onOpenUrl,
    this.onRequestKeyboard,
    this.paintExtension,
  });

  final Terminal terminal;
  final TerminalController controller;
  final TerminalInputController input;
  final GlobalKey<TerminalViewState>? terminalViewKey;
  final FocusNode? focusNode;
  final ScrollController? scrollController;
  final EdgeInsets padding;
  final TerminalTheme theme;
  final TerminalStyle textStyle;
  final bool keyboardEnabled;
  final bool showSoftKeyboard;
  final bool autofocus;
  final bool autoResize;
  final FocusOnKeyEventCallback? onKeyEvent;
  final ValueChanged<String>? onOpenUrl;
  final VoidCallback? onRequestKeyboard;
  final TerminalPaintExtension? paintExtension;

  @override
  State<TerminalInputView> createState() => _TerminalInputViewState();
}

class _TerminalInputViewState extends State<TerminalInputView> {
  final _viewKey = GlobalKey<TerminalViewState>();
  late FocusNode _focusNode;
  bool _geometryScheduled = false;
  Rect _cursorRect = Rect.zero;
  String _visibleOutput = '';

  @override
  void initState() {
    super.initState();
    assert(identical(widget.terminal, widget.input.terminal));
    _focusNode = widget.focusNode ?? FocusNode();
    WidgetsBinding.instance.addSemanticsEnabledListener(_scheduleGeometry);
    widget.input.addListener(_inputChanged);
    widget.terminal.addListener(_scheduleGeometry);
    widget.scrollController?.addListener(_scheduleGeometry);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _attach();
  }

  void _attach() {
    widget.controller.setSuspendPointerInput(!widget.keyboardEnabled);
    widget.input.attachView(
      focusNode: _focusNode,
      viewId: View.of(context).viewId,
      enabled: widget.keyboardEnabled,
      showSoftKeyboard: widget.showSoftKeyboard,
    );
  }

  @override
  void didUpdateWidget(TerminalInputView oldWidget) {
    super.didUpdateWidget(oldWidget);
    assert(identical(widget.terminal, widget.input.terminal));
    if (oldWidget.input != widget.input) {
      oldWidget.input.removeListener(_inputChanged);
      oldWidget.input.detachView();
      widget.input.addListener(_inputChanged);
    }
    if (oldWidget.terminal != widget.terminal) {
      oldWidget.terminal.removeListener(_scheduleGeometry);
      widget.terminal.addListener(_scheduleGeometry);
    }
    if (oldWidget.scrollController != widget.scrollController) {
      oldWidget.scrollController?.removeListener(_scheduleGeometry);
      widget.scrollController?.addListener(_scheduleGeometry);
    }
    if (oldWidget.focusNode != widget.focusNode) {
      widget.input.detachView();
      if (oldWidget.focusNode == null) _focusNode.dispose();
      _focusNode = widget.focusNode ?? FocusNode();
    }
    _attach();
  }

  void _inputChanged() {
    setState(() {});
    _scheduleGeometry();
  }

  void _scheduleGeometry() {
    if (_geometryScheduled) return;
    _geometryScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _geometryScheduled = false;
      if (!mounted) return;
      final view = (widget.terminalViewKey ?? _viewKey).currentState;
      if (view == null) return;
      final render = view.renderTerminal;
      if (!render.hasSize) return;
      final buffer = widget.terminal.buffer;
      var visible = '';
      if (WidgetsBinding.instance.semanticsEnabled && buffer.height > 0) {
        final first = render
            .getCellOffset(Offset.zero)
            .y
            .clamp(0, buffer.height - 1);
        final last = render
            .getCellOffset(Offset(0, render.size.height - .01))
            .y
            .clamp(first, buffer.height - 1);
        visible = buffer
            .getText(
              BufferRangeLine(
                CellOffset(0, first),
                CellOffset(buffer.viewWidth, last),
              ),
              true,
            )
            .trimRight();
      }
      if (_visibleOutput != visible) setState(() => _visibleOutput = visible);
      widget.input.setEditableGeometry(
        render.size,
        render.getTransformTo(null),
        view.cursorRect,
      );
      final box = context.findRenderObject()! as RenderBox;
      final globalCaret = view.globalCursorRect;
      final cursor = box.globalToLocal(globalCaret.topLeft) & globalCaret.size;
      if (cursor != _cursorRect) {
        _cursorRect = cursor;
        if (widget.input.composingText.isNotEmpty) setState(() {});
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeSemanticsEnabledListener(_scheduleGeometry);
    widget.input.removeListener(_inputChanged);
    widget.input.detachView();
    widget.terminal.removeListener(_scheduleGeometry);
    widget.scrollController?.removeListener(_scheduleGeometry);
    if (widget.focusNode == null) _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _scheduleGeometry();
    return Stack(
      fit: StackFit.expand,
      children: [
        // The console owns system insets; xterm also reads ambient padding.
        Semantics(
          container: true,
          label: _visibleOutput,
          child: MediaQuery.removePadding(
            context: context,
            removeTop: true,
            removeBottom: true,
            removeLeft: true,
            removeRight: true,
            child: TerminalView(
              widget.terminal,
              key: widget.terminalViewKey ?? _viewKey,
              controller: widget.controller,
              focusNode: _focusNode,
              scrollController: widget.scrollController,
              padding: widget.padding,
              theme: widget.theme,
              textStyle: widget.textStyle,
              paintExtension: widget.paintExtension,
              autofocus: widget.autofocus,
              autoResize: widget.autoResize,
              readOnly: !widget.keyboardEnabled,
              hardwareKeyboardOnly: true,
              onKeyEvent: (node, event) {
                final result = widget.onKeyEvent?.call(node, event);
                return result == KeyEventResult.handled
                    ? result!
                    : widget.input.handleKeyEvent(node, event);
              },
              onPaste: () async {
                // The app's paste path owns composition ordering as well.
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                if (mounted && data?.text != null) {
                  widget.input.paste(data!.text!);
                }
              },
              onTapUp: (_, cell) {
                if (widget.onOpenUrl != null &&
                    HardwareKeyboard.instance.isControlPressed) {
                  final url =
                      widget.terminal.hyperlinkAt(cell) ??
                      terminalWebLinkAt(widget.terminal, cell);
                  if (url != null) {
                    widget.onOpenUrl!(url);
                    return;
                  }
                }
                if (widget.keyboardEnabled &&
                    widget.terminal.mouseMode == MouseMode.none &&
                    widget.controller.selectionFor(widget.terminal.buffer) ==
                        null) {
                  final buffer = widget.terminal.buffer;
                  final row = buffer.absoluteCursorY;
                  if (cell.y == row && !widget.terminal.isUsingAltBuffer) {
                    final line = buffer.lines[row];
                    var target = cell.x.clamp(0, buffer.viewWidth - 1);
                    if (target > 0 && line.getWidth(target - 1) == 2) target--;
                    final left = target < buffer.cursorX;
                    final start = left ? target : buffer.cursorX;
                    final end = left ? buffer.cursorX : target;
                    for (var column = start; column < end; column++) {
                      if (column > 0 && line.getWidth(column - 1) == 2) {
                        continue;
                      }
                      widget.input.sendKey(
                        left ? TerminalKey.arrowLeft : TerminalKey.arrowRight,
                      );
                    }
                  }
                }
                if (widget.keyboardEnabled) {
                  if (widget.onRequestKeyboard != null) {
                    widget.onRequestKeyboard!();
                  } else {
                    widget.input.requestKeyboard();
                  }
                }
              },
            ),
          ),
        ),
        if (widget.input.composingText.isNotEmpty)
          Positioned.fill(
            child: IgnorePointer(
              child: CustomSingleChildLayout(
                delegate: _PreeditLayout(_cursorRect),
                child: ColoredBox(
                  color: widget.theme.background,
                  child: Text(
                    widget.input.composingText,
                    style: widget.textStyle.toTextStyle(
                      color: widget.theme.foreground,
                      underline: true,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _PreeditLayout extends SingleChildLayoutDelegate {
  _PreeditLayout(this.cursor);

  final Rect cursor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
    cursor.left.clamp(
      0,
      (size.width - childSize.width).clamp(0, double.infinity),
    ),
    cursor.top.clamp(
      0,
      (size.height - childSize.height).clamp(0, double.infinity),
    ),
  );

  @override
  bool shouldRelayout(_PreeditLayout oldDelegate) =>
      cursor != oldDelegate.cursor;
}
