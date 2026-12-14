// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../engine.dart';
import '../main.dart' show askText, confirm, showErrorDetails;
import '../editors.dart';
import '../ssh/app_session.dart';
import '../terminal/terminal_prompt.dart';
import 'sftp_transfer.dart';
import 'sftp_file_operations.dart';
import 'file_browser_listing.dart';
import 'file_drag_scope.dart';
import 'file_job_queue.dart';
import 'file_queue_panel.dart';
import 'file_preview.dart';
import 'file_dialogs.dart';
import '../tilde_design.dart';
import '../tilde_controls.dart';
import '../connection_status.dart';
import 'sftp_tree_transfer.dart';
import 'transfer.dart';
import '../l10n/strings.dart';

class FileBrowserPage extends StatefulWidget {
  const FileBrowserPage({
    super.key,
    required this.engine,
    required this.host,
    this.embedded = false,
    this.onPreview,
    this.initialDirectory,
    this.registerLeaveGuard,
  });
  final bool embedded;
  final String? initialDirectory;
  final void Function(FilePreview)? onPreview;
  final void Function(Future<bool> Function())? registerLeaveGuard;
  final AndroidEngine engine;
  final EngineRecord host;
  @override
  State<FileBrowserPage> createState() => _FileBrowserPageState();
}

class _FileBrowserPageState extends State<FileBrowserPage> {
  AppSshSession? _connection;
  SftpClient? _files;
  Future<void>? _connecting;
  List<SftpName> _entries = [];
  String _path = '', _status = deviceStrings.loggingInForFileTransfer;
  bool _editingAddress = false, _searching = false;
  bool get _opening => _connecting != null;
  String? _error;
  bool _loading = true, _leaving = false;
  int _request = 0, _historyIndex = -1, _connectGeneration = 0;
  final _history = <String>[], _favorites = <String>{}, _recent = <String>[];
  final _address = TextEditingController();
  final _filter = TextEditingController();
  final _filterFocus = FocusNode();
  final _listingKey = GlobalKey<FileBrowserListingState>();
  List<SftpName> _selected = [];
  final _addressFocus = FocusNode();
  final _queue = FileJobQueue();
  final _staged = <EngineRecord>[];
  TransferControl? _operationControl;
  Future<void>? _operation;
  DateTime _lastProgress = DateTime.fromMillisecondsSinceEpoch(0);
  List<({String path, SftpName entry})> _clipboard = [];
  bool _cut = false;
  FileDragScope? _platform;
  bool _settingsLoaded = false;
  @override
  void initState() {
    super.initState();
    widget.engine.enterFileBrowser();
    _queue.addListener(_changed);
    widget.registerLeaveGuard?.call(_canLeave);
    unawaited(_connect());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _platform = FileDragScope.of(context);
    if (!_settingsLoaded) {
      _settingsLoaded = true;
      unawaited(_guard(_loadLocations));
    }
  }

  Future<void> _loadLocations() async {
    final saved = await _platform?.readSetting?.call(
      'fileLocations.${widget.host['id']}',
    );
    if (saved is Map && mounted) {
      setState(() {
        _favorites.addAll(
          (saved['favorites'] as List? ?? []).whereType<String>(),
        );
        _recent.addAll((saved['recent'] as List? ?? []).whereType<String>());
      });
    }
  }

  void _saveLocations() {
    unawaited(
      _platform?.writeSetting
          ?.call('fileLocations.${widget.host['id']}', {
            'favorites': _favorites.toList(),
            'recent': _recent.toList(),
          })
          .catchError((Object _) {}),
    );
  }

  Future<void> _guard(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _progress() {
    final now = DateTime.now();
    if (now.difference(_lastProgress).inMilliseconds >= 80) {
      _lastProgress = now;
      _queue.changed();
    }
  }

  bool get _connected =>
      _files?.isClosed == false && _connection?.connected == true && !_leaving;
  bool get _enabled => _connected && !_loading && _operationControl == null;
  String _parent(String path) {
    final trimmed = path.length > 1 && path.endsWith('/')
        ? path.substring(0, path.length - 1)
        : path;
    final index = trimmed.lastIndexOf('/');
    return index <= 0 ? '/' : trimmed.substring(0, index);
  }

  void _closeSearch() {
    _filter.clear();
    _listingKey.currentState?.filterChanged();
    setState(() => _searching = false);
  }

  void _editAddress() {
    setState(() {
      _editingAddress = true;
      _searching = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _addressFocus.requestFocus();
        _address.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _address.text.length,
        );
      }
    });
  }

  Future<void> _connect({bool reuseTransport = false}) {
    final pending = _connecting;
    if (pending != null) return pending;
    final generation = ++_connectGeneration;
    return _connecting = _openConnection(generation, reuseTransport)
        .whenComplete(() {
          if (generation == _connectGeneration) {
            _connecting = null;
            _changed();
          }
        });
  }

  Future<void> _openConnection(int generation, bool reuseTransport) async {
    final contextStrings = deviceStrings;
    final previous = _connection;
    ++_request;
    _queue.suspended = true;
    setState(() {
      _files = null;
      _leaving = false;
      _loading = true;
      _error = null;
      _status = '';
    });
    bool current() => mounted && !_leaving && generation == _connectGeneration;
    try {
      SftpClient? files;
      if (reuseTransport && previous != null && previous.connected) {
        try {
          files = await previous.openSftp().timeout(
            const Duration(seconds: 30),
          );
        } catch (_) {
          // The transport may close before the session reports disconnection.
        }
      }
      if (files == null && current()) {
        _connection = null;
        await previous?.dispose();
        if (!current()) return;
        final connection = await widget.engine.createFileConnection(
          widget.host['id'] as int,
          onChanged: _connectionChanged,
        );
        if (!current()) {
          await connection.dispose();
          return;
        }
        _connection = connection;
        await connection.connect();
        if (!current()) return;
        if (!connection.connected) {
          throw StateError(
            row(connection.record['progress'])['message'] as String? ??
                contextStrings.couldNotLogInForFileTransfer,
          );
        }
        files = await connection.openSftp().timeout(
          const Duration(seconds: 30),
        );
      }
      if (!current() || files == null) {
        await files?.close();
        return;
      }
      final opened = files;
      _files = opened;
      unawaited(
        opened.done.then(
          (_) => _lostListing(opened),
          onError: (Object _) => _lostListing(opened),
        ),
      );
      await _navigate(
        _path.isEmpty ? (widget.initialDirectory ?? '.') : _path,
        restoring: true,
      );
      if (current() && identical(_files, opened) && _connected) {
        _queue.suspended = false;
      }
    } catch (error) {
      if (mounted && generation == _connectGeneration) {
        setState(() {
          _error = '$error';
          _loading = false;
        });
      }
    }
  }

  void _connectionChanged() {
    if (!mounted || _leaving) return;
    final files = _files;
    if (files != null && _connection?.connected != true) {
      _lostListing(files);
    } else {
      _changed();
    }
  }

  void _lostListing(SftpClient files) {
    if (!mounted || _leaving || !identical(_files, files)) return;
    ++_request;
    _queue.suspended = true;
    setState(() {
      _files = null;
      _loading = false;
      _error = context.l10n.serverConnectionLost;
    });
    if (!_opening &&
        _path.isNotEmpty &&
        _connection?.record['disconnectReason'] != 'USER_REQUESTED') {
      unawaited(_connect(reuseTransport: true));
    }
  }

  Future<void> _navigate(
    String path, {
    bool record = true,
    bool quiet = false,
    bool restoring = false,
    int? historyIndex,
  }) async {
    final files = _files;
    if (files == null || !mounted || _leaving) return;
    final request = ++_request;
    if (!quiet) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final absolute = await files
          .absolute(path)
          .timeout(const Duration(seconds: 30));
      final entries = await files
          .listdir(absolute)
          .timeout(const Duration(seconds: 30));
      entries.removeWhere(
        (entry) => entry.filename == '.' || entry.filename == '..',
      );
      if (!mounted || request != _request) return;
      setState(() {
        if (historyIndex != null) {
          _historyIndex = historyIndex;
        } else if (record &&
            (_historyIndex < 0 || _history[_historyIndex] != absolute)) {
          _history.removeRange(_historyIndex + 1, _history.length);
          _history.add(absolute);
          _historyIndex = _history.length - 1;
        }
        _path = absolute;
        _entries = entries;
        _address.text = absolute;
        if (!quiet) _status = '';
        _recent
          ..remove(absolute)
          ..insert(0, absolute);
        if (_recent.length > 12) _recent.removeLast();
      });
      _saveLocations();
    } catch (error) {
      if (!mounted || request != _request) return;
      if (restoring && path != '.' && _connected) {
        await _navigate('.', restoring: true);
      } else {
        setState(() {
          _error = '$error';
          if (restoring) {
            _path = '';
            _entries = [];
            _files = null;
          }
        });
      }
    } finally {
      if (mounted && request == _request && _loading) {
        setState(() => _loading = false);
      }
    }
  }

  void _refreshAt(String directory) {
    if (mounted && !_leaving && _path == directory) {
      unawaited(_navigate(directory, record: false, quiet: true));
    }
  }

  bool _locked(SftpName entry) =>
      _queue.locks(remoteChild(_path, entry.filename));
  Future<void> _open(SftpName entry) async {
    final path = remoteChild(_path, entry.filename);
    try {
      if (entry.attr.isDirectory ||
          (entry.attr.isSymbolicLink &&
              (await _files!.stat(path)).isDirectory)) {
        if (mounted) await _navigate(path);
      } else {
        await _preview(path, entry);
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<Uint8List> _read(String path) async {
    final contextStrings = context.l10n;
    final channel = await _connection!.openSftp();
    try {
      final file = await channel.open(path);
      try {
        final size = (await file.stat()).size;
        if (size == null || size > 4 * 1024 * 1024) {
          throw StateError(
            contextStrings.previewSupportsFilesUpTo4MibDownloadThe,
          );
        }
        return await file.readBytes(length: size);
      } finally {
        await file.close();
      }
    } finally {
      await channel.close();
    }
  }

  Future<void> _preview(
    String path,
    SftpName? entry, {
    bool create = false,
  }) async {
    final contextStrings = context.l10n;
    SftpFileAttrs? original = entry?.attr;
    Future<void> saveContents(String targetPath, Uint8List bytes) async {
      final job = _queue.add(contextStrings.saveFile, targetPath, (job) async {
        final transfer = SftpTransfer(
          files: _files!,
          openChannel: _connection!.openSftp,
        );
        final exists = await transfer.exists(targetPath);
        int? permissions;
        if (exists) {
          final current = await _files!.stat(targetPath, followLink: false);
          if (current.isSymbolicLink || current.isDirectory) {
            throw StateError(
              contextStrings.theEditorCannotOverwriteFoldersOrSymbolicLinks,
            );
          }
          permissions = current.mode == null
              ? null
              : current.mode!.value & 0xfff;
          if (targetPath != path ||
              original == null ||
              current.size != original!.size ||
              current.modifyTime != original!.modifyTime) {
            if (!mounted ||
                !await confirm(
                  context,
                  targetPath == path
                      ? contextStrings.serverFileChanged
                      : contextStrings.aFileWithTheSameNameExists,
                  targetPath == path
                      ? contextStrings
                            .theServerFileChangedAfterEditingBeganOverwriteIt(
                              (targetPath).toString(),
                            )
                      : contextStrings.overwriteTheExistingFile(
                          (targetPath).toString(),
                        ),
                  action: contextStrings.overwrite,
                  destructive: false,
                )) {
              throw TransferCancelled();
            }
          }
        }
        final temporary = await Directory.systemTemp.createTemp('tilde-edit-');
        try {
          final file = await File('${temporary.path}/data').writeAsBytes(bytes);
          await transfer.upload(
            file,
            targetPath,
            control: job.control,
            overwrite: exists,
            permissions: permissions,
            onProgress: (_) => _progress(),
          );
          if (targetPath == path) {
            original = await _files!.stat(targetPath, followLink: false);
          }
        } finally {
          await temporary.delete(recursive: true);
        }
        _refreshAt(_parent(targetPath));
      });
      await job.wait();
    }

    final preview = FilePreview(
      path: path,
      size: entry?.attr.size,
      host: '${widget.host['nickname']}',
      onDownload: entry == null
          ? null
          : () =>
                _guard(() => _downloadMany([entry], directory: _parent(path))),
      newFile: create,
      load: () async {
        if (create) return Uint8List(0);
        if (!_connected) {
          await _connect();
          if (!_connected) {
            throw StateError(
              contextStrings.couldNotReconnectToTheServerCheckAuthenticationIn,
            );
          }
        }
        return _read(path);
      },
      save: (bytes) => saveContents(path, bytes),
      saveCopy: (bytes) async {
        final destination = await askText(
          context,
          contextStrings.saveACopyElsewhere,
          initial: path,
          action: contextStrings.saveCopy,
          hintText: '/home/user/copy.txt',
          validator: (value) {
            final target = value?.trim() ?? '';
            if (!target.startsWith('/') || target.endsWith('/')) {
              return contextStrings.enterAnAbsolutePathIncludingTheFileName;
            }
            if (target == path) {
              return contextStrings.enterAPathDifferentFromTheOriginal;
            }
            return null;
          },
        );
        if (destination == null) return null;
        await saveContents(destination.trim(), bytes);
        return destination.trim();
      },
    );
    if (widget.onPreview != null) {
      widget.onPreview!(preview);
      return;
    }
    await Navigator.of(
      context,
    ).push<void>(MaterialPageRoute(builder: (_) => preview));
  }

  Future<void> _newFile() async {
    final contextStrings = context.l10n;
    final directory = _path;
    final name = await askText(
      context,
      contextStrings.newFile,
      validator: remoteNameError,
      action: contextStrings.create,
    );
    if (name == null || !mounted) return;
    final path = remoteChild(directory, name);
    if (await SftpTransfer(
      files: _files!,
      openChannel: _connection!.openSftp,
    ).exists(path)) {
      if (mounted) {
        setState(
          () => _error = contextStrings.anItemWithTheSameNameAlreadyExists,
        );
      }
      return;
    }
    if (mounted) await _preview(path, null, create: true);
  }

  Future<String?> _renameTo(SftpName entry, String name) async {
    final contextStrings = context.l10n;
    final directory = _path;
    if (_locked(entry)) return contextStrings.thisItemIsBeingTransferred;
    try {
      final job = _queue.add(
        contextStrings.rename,
        remoteChild(directory, name),
        (job) async {
          await job.control.ready;
          await SftpFileOperations(
            _files!,
          ).rename(directory, entry.filename, name);
          _refreshAt(directory);
        },
        paths: {remoteChild(directory, entry.filename)},
      );
      await job.wait();
      return null;
    } catch (error) {
      return '$error';
    }
  }

  Future<void> _rename(SftpName entry) async {
    final contextStrings = context.l10n;
    final name = await askText(
      context,
      contextStrings.rename,
      initial: entry.filename,
      validator: remoteNameError,
      action: contextStrings.change,
    );
    if (name == null || !mounted) return;
    final error = await _renameTo(entry, name);
    if (error != null && mounted) setState(() => _error = error);
  }

  Future<void> _createDirectory() async {
    final contextStrings = context.l10n;
    final directory = _path;
    final name = await askText(
      context,
      contextStrings.newFolder,
      validator: remoteNameError,
      action: contextStrings.create,
    );
    if (name == null || !mounted) return;
    await _runOperation(contextStrings.creatingFolder, (
      files,
      _,
      completed,
    ) async {
      await files.createDirectory(directory, name);
      return contextStrings.folderCreated;
    }, paths: {remoteChild(directory, name)});
  }

  Future<void> _deleteMany(List<SftpName> entries) async {
    final contextStrings = context.l10n;
    if (entries.isEmpty || entries.any(_locked)) return;
    final paths = entries
        .map((entry) => remoteChild(_path, entry.filename))
        .toList();
    final plan = DeletePlan();
    final inspector = SftpFileOperations(_files!);
    final counts = Future<Map<String, int>>(() async {
      final result = <String, int>{};
      for (var i = 0; i < paths.length; i++) {
        result[entries[i].filename] = await inspector.inspectDelete(
          paths[i],
          plan,
        );
      }
      return result;
    });
    if (await showTildeSheet<bool>(
              context: context,
              isScrollControlled: true,
              builder: (_) =>
                  FileDeletePrompt(entries: entries, counts: counts),
            ) !=
            true ||
        !mounted) {
      return;
    }
    await _runOperation(
      contextStrings.deleting,
      (files, control, completed) async {
        plan.failedPath = null;
        for (final path in paths) {
          await files.delete(
            path,
            control: control,
            allowed: plan,
            onDeleted: (_) {
              _status = contextStrings.deletingItems(
                plan.deleted.length.toString(),
              );
              _changed();
            },
          );
        }
        final skipped = plan.status.values
            .where((s) => s == DeleteStatus.changed || s == DeleteStatus.added)
            .length;
        return skipped == 0
            ? contextStrings.deletedItems(plan.deleted.length.toString())
            : contextStrings.fileDeleteSkipped(
                plan.deleted.length.toString(),
                skipped.toString(),
              );
      },
      deletion: plan,
      partialResult: () => plan.deleted.isEmpty
          ? ''
          : contextStrings.itemsWereDeleted(plan.deleted.length.toString()),
      paths: paths.toSet(),
    );
  }

  Future<void> _permissions(List<SftpName> entries) async {
    final contextStrings = context.l10n;
    if (entries.isEmpty || entries.any(_locked)) return;
    final paths = entries
        .map((entry) => remoteChild(_path, entry.filename))
        .toList();
    final value = await showTildeSheet<int>(
      context: context,
      isScrollControlled: true,
      builder: (_) => FilePermissionsPrompt(
        names: entries.map((entry) => entry.filename).toList(),
        initial: entries.first.attr.mode == null
            ? null
            : entries.first.attr.mode!.value & 0xfff,
      ),
    );
    if (value == null || !mounted) return;
    await _runOperation(contextStrings.changingPermissions, (
      _,
      control,
      completed,
    ) async {
      for (final path in paths) {
        if (completed.contains(path)) continue;
        await control.ready;
        final attr = await _files!
            .stat(path, followLink: false)
            .timeout(const Duration(seconds: 30));
        if (attr.isSymbolicLink) {
          throw StateError(
            contextStrings.symbolicLinkPermissionsWillNotBeChanged,
          );
        }
        await _files!
            .setStat(path, SftpFileAttrs(mode: SftpFileMode.value(value)))
            .timeout(const Duration(seconds: 30));
        completed.add(path);
      }
      return contextStrings.permissionsChanged;
    }, paths: paths.toSet());
  }

  void _notice(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    if (tildePointer(context)) {
      setState(() => _status = message);
      return;
    }
    setState(() => _status = '');
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), action: action));
  }

  Future<void> _runOperation(
    String status,
    Future<String> Function(SftpFileOperations, TransferControl, Set<String>)
    action, {
    String Function()? partialResult,
    DeletePlan? deletion,
    Set<String> paths = const {},
  }) {
    if (!_enabled) return Future.value();
    final directory = _path;
    final job = _queue.add(status, paths.firstOrNull ?? directory, (job) async {
      final contextStrings = context.l10n;
      if (mounted) {
        setState(() {
          _operationControl = job.control;
          _error = null;
          _status = status;
        });
      }
      try {
        await job.control.ready;
        final result = await action(
          SftpFileOperations(_files!),
          job.control,
          job.completedPaths,
        );
        _notice(result);
      } on TransferCancelled {
        if (mounted) {
          _notice(
            contextStrings.operationCancelled(
              (partialResult?.call() ?? '').toString(),
            ),
          );
        }
        rethrow;
      } catch (error) {
        if (mounted && deletion == null) {
          _error = '$error';
          _notice(
            contextStrings.couldNotCompleteOperation2(
              (partialResult?.call() ?? '').toString(),
            ),
          );
        }
        rethrow;
      } finally {
        if (mounted) setState(() => _operationControl = null);
        _refreshAt(directory);
      }
    }, paths: paths);
    job.deletion = deletion;
    return _operation = () async {
      try {
        await job.wait();
      } catch (_) {
        /* The queue retains the error for retry. */
      }
    }();
  }

  Future<void> _copy(List<SftpName> entries, {bool cut = false}) async {
    final contextStrings = context.l10n;
    if (entries.isEmpty || cut && entries.any(_locked)) return;
    final directory = _path;
    _clipboard = [
      for (final entry in entries)
        (path: remoteChild(directory, entry.filename), entry: entry),
    ];
    _cut = cut;
    if (!tildePointer(context)) _listingKey.currentState?.clearSelection();
    await Clipboard.setData(
      ClipboardData(text: _clipboard.map((item) => item.path).join('\n')),
    );
    if (!cut &&
        _platform?.copyRemoteFiles != null &&
        !entries.any((entry) => entry.attr.isDirectory)) {
      await _platform!.copyRemoteFiles!(
        entries,
        (entry, destination, control) =>
            _exportFrom(directory, entry, destination, control),
        _clipboard.map((item) => item.path).join('\n'),
      );
    }
    if (mounted && !tildePointer(context)) {
      _listingKey.currentState?.clearSelection();
      setState(() {});
    } else if (mounted) {
      _notice(
        contextStrings.itemsPasteInTheDestinationFolder(
          (entries.length).toString(),
          (cut ? contextStrings.cut : contextStrings.copy2).toString(),
        ),
      );
    }
  }

  Future<void> _paste() async {
    final contextStrings = context.l10n;
    final directory = _path;
    final text = _clipboard.isEmpty
        ? null
        : await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted || !_enabled) return;
    if (_clipboard.isNotEmpty &&
        text?.text == _clipboard.map((item) => item.path).join('\n')) {
      final items = List.of(_clipboard);
      final cut = _cut;
      _enqueueRemote(items, directory, move: cut);
      if (cut) {
        setState(() {
          _clipboard = [];
          _cut = false;
        });
      }
      return;
    }
    final paths = await _platform?.readLocalFiles?.call();
    if (!mounted || !_enabled) return;
    if (paths != null && paths.isNotEmpty) {
      await _uploadPaths(paths, directory);
    } else if (mounted) {
      _notice(contextStrings.noFilesToPaste);
    }
  }

  Future<void> _moveMany(List<SftpName> entries) async {
    if (entries.isEmpty || entries.any(_locked)) return;
    final source = _path;
    final target = await showTildeSheet<String>(
      context: context,
      isScrollControlled: true,
      maxWidth: 560,
      builder: (_) => RemoteFolderPicker(
        names: entries.map((entry) => entry.filename).toList(),
        files: _files!,
        path: source,
        favorites: _favorites.toList(),
      ),
    );
    if (target == null || !mounted) return;
    final absolute = await _files!.absolute(target);
    _enqueueRemote(
      [
        for (final entry in entries)
          (path: remoteChild(source, entry.filename), entry: entry),
      ],
      absolute,
      move: true,
    );
  }

  void _enqueueRemote(
    List<({String path, SftpName entry})> entries,
    String target, {
    required bool move,
  }) {
    final contextStrings = context.l10n;
    for (final item in entries) {
      final destination = remoteChild(target, item.entry.filename);
      if (destination == item.path || destination.startsWith('${item.path}/')) {
        setState(
          () => _error = context.l10n.cannotMoveOrCopyToTheSameLocationOr,
        );
        continue;
      }
      _queue.add(
        move ? context.l10n.move2 : context.l10n.copyTemporaryDownloadAndUpload,
        destination,
        (job) async {
          if (move) {
            await job.control.ready;
            await SftpFileOperations(_files!).move(item.path, destination);
          } else {
            final temporary = await Directory.systemTemp.createTemp(
              'tilde-copy-',
            );
            try {
              final tree = SftpTreeTransfer(_files!, _connection!.openSftp);
              job.completedPaths.clear();
              final local = localDestination(
                temporary,
                item.entry.filename,
              ).path;
              final plan = await tree.planDownload(
                item.path,
                local,
                job.control,
              );
              final requiredBytes = plan.fold<int>(
                0,
                (total, entry) => total + (entry.size ?? 0),
              );
              if (requiredBytes > 0) {
                final available = await widget.engine.query(
                  'file.tempAvailableBytes',
                );
                if (available is int && available < requiredBytes) {
                  throw StateError(
                    contextStrings.copyNeedsSpace(
                      formatBytes(requiredBytes),
                      formatBytes(available),
                    ),
                  );
                }
              }
              await tree.run(
                plan,
                upload: false,
                job: job,
                resolve: _conflicts(job, upload: false),
                changed: _progress,
              );
              job.completedPaths.clear();
              await tree.run(
                await tree.planUpload(local, destination, job.control),
                upload: true,
                job: job,
                resolve: _conflicts(job, upload: true),
                changed: _progress,
              );
            } finally {
              await temporary.delete(recursive: true);
            }
          }
          _refreshAt(target);
          _refreshAt(_parent(item.path));
        },
        paths: {item.path},
      );
    }
  }

  ResolveFileConflict _conflicts(FileJob job, {required bool upload}) {
    String? policy;
    return (source, existing) async {
      String? action = policy;
      if (action == null) {
        if (!mounted || _leaving) throw TransferCancelled();
        final result = await showTildeSheet<({String action, bool apply})>(
          context: context,
          isScrollControlled: true,
          builder: (_) => FileConflictPrompt(
            destination: source.destination,
            sourceSize: source.size,
            sourceModified: source.modified == null
                ? null
                : upload
                ? source.modified! ~/ 1000
                : source.modified,
            existing: existing,
            upload: upload,
            currentFile: job.completedFiles + 1,
            totalFiles: job.totalFiles,
          ),
        );
        if (result == null || result.action == 'cancel') {
          throw TransferCancelled();
        }
        action = result.action;
        if (result.apply) policy = action;
      }
      if (action == 'skip') return null;
      if (action == 'keep') {
        final separator = source.destination.lastIndexOf(RegExp(r'[/\\]'));
        final directory = source.destination.substring(0, separator + 1),
            name = source.destination.substring(separator + 1);
        final dot = name.lastIndexOf('.');
        final stem = dot > 0 ? name.substring(0, dot) : name,
            extension = dot > 0 ? name.substring(dot) : '';
        for (var suffix = 1; ; suffix++) {
          await job.control.ready;
          final candidate = '$directory$stem ($suffix)$extension';
          final exists = upload
              ? await SftpTransfer(
                  files: _files!,
                  openChannel: _connection!.openSftp,
                ).exists(candidate)
              : await FileSystemEntity.type(candidate, followLinks: false) !=
                    FileSystemEntityType.notFound;
          if (!exists) return (path: candidate, overwrite: false);
        }
      }
      return (path: source.destination, overwrite: true);
    };
  }

  final _reviewing = <FileJob>{};
  Future<void> _retryJob(FileJob job, BuildContext source) async {
    if (!_connected || _connecting != null) {
      if (ModalRoute.of(source) != ModalRoute.of(context) &&
          ModalRoute.of(source)?.isCurrent == true) {
        Navigator.of(source).pop();
      }
      await _connect();
    }
    if (!mounted || !_connected) return;
    final deletion = job.deletion;
    if (deletion == null) {
      _queue.retry(job);
      return;
    }
    if (!_reviewing.add(job)) return;
    try {
      final files = SftpFileOperations(_files!);
      deletion.status.removeWhere((_, state) => state != DeleteStatus.deleted);
      for (final path in job.paths) {
        await files.delete(
          path,
          allowed: deletion,
          control: TransferControl(),
          reviewOnly: true,
        );
      }
      // A path missing from this review must not be deleted if it reappears.
      for (final name in deletion.allowed.keys) {
        if (!deletion.status.containsKey(name)) {
          deletion.excluded.add(name);
          deletion.status[name] = DeleteStatus.changed;
        }
      }
      if (!mounted || !_connected) return;
      final confirmed = await showTildeSheet<bool>(
        context: context,
        isScrollControlled: true,
        useDialog: MediaQuery.sizeOf(context).width >= 840,
        builder: (_) => FileDeleteReview(job: job),
      );
      if (mounted && confirmed == true && deletion.remaining > 0) {
        _queue.retry(job);
      }
    } catch (error) {
      if (mounted) await showErrorDetails(context, error);
    } finally {
      _reviewing.remove(job);
    }
  }

  Future<bool> _uploadDirectoryExists(SftpClient files, String path) async {
    try {
      final attrs = await files.stat(path).timeout(SftpTreeTransfer.timeout);
      return attrs.mode == null || attrs.isDirectory;
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) return false;
      rethrow;
    }
  }

  Future<void> _uploadPaths(
    List<String> paths,
    String target, {
    Map<String, String> names = const {},
  }) async {
    final contextStrings = context.l10n;
    if (!mounted || _leaving) return;
    for (final path in paths) {
      final destination = remoteChild(target, names[path] ?? fileName(path));
      List<TreeEntry>? plan;
      var attempted = false;
      _queue.add(contextStrings.upload, destination, (job) async {
        var recovered = false;
        var wrote = false;
        while (true) {
          await job.control.ready;
          if (!mounted || _leaving) throw TransferCancelled();
          final files = _files;
          final connection = _connection;
          try {
            if (files == null || connection == null || !_connected) {
              throw SftpAbortError(contextStrings.serverConnectionLost);
            }
            if (attempted && !await _uploadDirectoryExists(files, target)) {
              await job.control.ready;
              if (!mounted || !_connected) throw TransferCancelled();
              final folder = await showTildeSheet<String>(
                context: context,
                isScrollControlled: true,
                maxWidth: 560,
                builder: (_) => RemoteFolderPicker(
                  files: files,
                  path: _path,
                  favorites: _favorites.toList(),
                  missingUploadFolder: target,
                ),
              );
              await job.control.ready;
              if (folder != null && mounted && _connected) {
                await _uploadPaths([path], folder, names: names);
                job.retryable = false;
              }
              throw TransferCancelled();
            }
            attempted = true;
            final tree = SftpTreeTransfer(files, connection.openSftp);
            plan ??= await tree.planUpload(path, destination, job.control);
            await tree.run(
              plan!,
              upload: true,
              job: job,
              resolve: _conflicts(job, upload: true),
              changed: _progress,
              beforeRemoteWrite: () => wrote = true,
            );
            break;
          } catch (error) {
            if (!mounted ||
                _leaving ||
                job.control.cancelled ||
                error is TransferCancelled) {
              throw TransferCancelled();
            }
            final disconnected =
                !_connected ||
                files != _files ||
                error is SftpAbortError ||
                error is SSHDisconnectError ||
                error is SSHSocketError ||
                error is SocketException;
            if (!disconnected) rethrow;
            if (!_connected) _queue.suspended = true;
            if (wrote ||
                recovered ||
                (identical(_connection, connection) &&
                    connection?.record['disconnectReason'] ==
                        'USER_REQUESTED')) {
              rethrow;
            }
            recovered = true;
            if (!_connected || identical(files, _files) || _opening) {
              await _connect();
            }
            if (!_connected) rethrow;
          }
        }
        _refreshAt(target);
      });
    }
  }

  Future<void> _pickUpload() async {
    final target = _path;
    try {
      final staged = row(await widget.engine.query('file.pickUpload'));
      if (staged['path'] is! String) return;
      _staged.add(staged);
      await _uploadPaths(
        [staged['path'] as String],
        target,
        names: {staged['path'] as String: staged['name'] as String},
      );
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _uploadFolder() async {
    final target = _path;
    final folder = await _platform?.chooseDirectory?.call();
    if (folder != null) await _uploadPaths([folder], target);
  }

  void _downloadComplete(String filename, FileJob job) {
    if (!mounted || _leaving || tildePointer(context)) return;
    final strings = context.l10n;
    final reveal = job.reveal;
    _notice(
      '$filename · ${strings.download} · ${strings.completed2}',
      action: reveal == null
          ? null
          : SnackBarAction(
              label: strings.openFolder,
              onPressed: () => _guard(reveal),
            ),
    );
  }

  Future<void> _downloadMany(
    List<SftpName> entries, {
    String? directory,
  }) async {
    final contextStrings = context.l10n;
    if (entries.isEmpty) return;
    final sourceDirectory = directory ?? _path;
    if (entries.length == 1 && !entries.single.attr.isDirectory) {
      final entry = entries.single;
      final source = remoteChild(sourceDirectory, entry.filename);
      try {
        Future<Map<String, dynamic>> prepare() async => row(
          await widget.engine.query('file.prepareDownload', {
            'name': entry.filename,
          }),
        );
        var staged = await prepare();
        if (staged['path'] is! String) return;
        _staged.add(staged);
        _queue.add(
          contextStrings.download,
          staged['uri'] as String? ?? entry.filename,
          (job) async {
            if (!_staged.contains(staged)) {
              staged = await prepare();
              if (staged['path'] is! String) throw TransferCancelled();
              _staged.add(staged);
            }
            await SftpTransfer(
              files: _files!,
              openChannel: _connection!.openSftp,
            ).download(
              source,
              File(staged['path'] as String),
              control: job.control,
              overwrite: true,
              onProgress: (_) => _progress(),
            );
            final saved = await widget.engine.query('file.finishTransfer', {
              ...staged,
              'save': true,
            });
            _staged.remove(staged);
            if (saved == false) throw TransferCancelled();
            _downloadComplete(entry.filename, job);
          },
          paths: {source},
        );
      } catch (error) {
        if (mounted) setState(() => _error = '$error');
      }
    } else {
      final directory = await _platform?.chooseDirectory?.call();
      if (directory == null) {
        if (_platform?.chooseDirectory == null && mounted) {
          setState(
            () => _error = contextStrings
                .choosingAFolderDestinationIsUnsupportedOnThisPlatform,
          );
        }
        return;
      }
      for (final entry in entries) {
        final source = remoteChild(sourceDirectory, entry.filename),
            target = localDestination(
              Directory(directory),
              entry.filename,
            ).path;
        List<TreeEntry>? plan;
        _queue.add(
          contextStrings.download,
          target,
          (job) async {
            final tree = SftpTreeTransfer(_files!, _connection!.openSftp);
            plan ??= await tree.planDownload(source, target, job.control);
            await tree.run(
              plan!,
              upload: false,
              job: job,
              resolve: _conflicts(job, upload: false),
              changed: _progress,
            );
            _downloadComplete(entry.filename, job);
          },
          paths: {source},
          reveal: _platform?.revealFolder == null
              ? null
              : () => _platform!.revealFolder!(directory),
        );
      }
    }
  }

  Future<void> _exportFrom(
    String directory,
    SftpName entry,
    File destination,
    TransferControl control,
  ) async {
    final contextStrings = context.l10n;
    if (!_connected) throw StateError(contextStrings.connectionClosed2);
    final source = remoteChild(directory, entry.filename);
    final job = _queue.add(
      contextStrings.downloadToFileManager,
      destination.path,
      (job) async {
        job.control = control;
        final tree = SftpTreeTransfer(_files!, _connection!.openSftp);
        await tree.run(
          await tree.planDownload(source, destination.path, control),
          upload: false,
          job: job,
          resolve: (entry, existing) async => throw StateError(
            contextStrings.theTemporaryExportPathAlreadyExists,
          ),
          changed: _progress,
        );
      },
      paths: {source},
      retryable: false,
    );
    await job.wait();
  }

  Future<bool> _canLeave() async {
    final contextStrings = context.l10n;
    if (!_queue.busy && _operationControl == null) return true;
    if (!await confirm(
      context,
      contextStrings.cancelTransfersAndClose,
      contextStrings.cancelActiveTransfersAndQueuedOperationsInThisTab,
      action: contextStrings.cancelTransfersAndClose,
    )) {
      return false;
    }
    _leaving = true;
    for (final job in _queue.jobs) {
      if (job.state == FileJobState.pending ||
          job.state == FileJobState.running) {
        _queue.cancel(job);
      }
    }
    _operationControl?.cancel();
    await _queue.drained;
    await _operation;
    return true;
  }

  Future<void> _cancelAndLeave() async {
    if (_leaving || !await _canLeave()) return;
    _leaving = true;
    for (final job in _queue.jobs) {
      if (job.state == FileJobState.pending ||
          job.state == FileJobState.running) {
        _queue.cancel(job);
      }
    }
    _operationControl?.cancel();
    _changed();
    await _queue.drained;
    await _operation;
    if (mounted) Navigator.pop(context);
  }

  @override
  void dispose() {
    _leaving = true;
    _operationControl?.cancel();
    widget.engine.leaveFileBrowser();
    _queue.removeListener(_changed);
    _queue.dispose();
    unawaited(_connection?.dispose());
    for (final staged in _staged) {
      unawaited(
        widget.engine
            .query('file.finishTransfer', {...staged, 'save': false})
            .catchError((Object _) {}),
      );
    }
    _address.dispose();
    _filter.dispose();
    _filterFocus.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  List<Widget> _selectionActions() => [
    TextButton.icon(
      onPressed: _connected
          ? () => _guard(() => _downloadMany(_selected))
          : null,
      icon: const Icon(Icons.download_outlined, size: 18),
      label: Text(context.l10n.download),
    ),
    TextButton(
      onPressed: _connected ? () => _guard(() => _copy(_selected)) : null,
      child: Text(context.l10n.copy2),
    ),
    TextButton(
      onPressed: _enabled && !_selected.any(_locked)
          ? () => _guard(() => _moveMany(_selected))
          : null,
      child: Text(context.l10n.move2),
    ),
    TextButton(
      style: TextButton.styleFrom(
        foregroundColor: Theme.of(context).colorScheme.error,
      ),
      onPressed: _enabled && !_selected.any(_locked)
          ? () => _guard(() => _deleteMany(_selected))
          : null,
      child: Text(context.l10n.delete),
    ),
  ];
  List<Widget> _normalActions() => [
    FilledButton.icon(
      onPressed: _connected ? _pickUpload : null,
      icon: const Icon(Icons.upload_outlined, size: 18),
      label: Text(context.l10n.upload),
    ),
    if (_platform?.chooseDirectory != null)
      TextButton(
        onPressed: _connected ? () => _guard(_uploadFolder) : null,
        child: Text(context.l10n.uploadFolder),
      ),
    TextButton.icon(
      onPressed: _enabled ? _newFile : null,
      icon: const Icon(Icons.note_add_outlined, size: 18),
      label: Text(context.l10n.newFile),
    ),
    TextButton.icon(
      onPressed: _enabled ? _createDirectory : null,
      icon: const Icon(Icons.create_new_folder_outlined, size: 18),
      label: Text(context.l10n.newFolder),
    ),
  ];

  void _search() {
    setState(() {
      _searching = true;
      _editingAddress = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searching) _filterFocus.requestFocus();
    });
  }

  List<Widget> _mobileActions(FileBrowserListing listing) {
    final strings = context.l10n;
    PopupMenuItem<VoidCallback> item(String label, VoidCallback? action) =>
        PopupMenuItem(
          value: action,
          enabled: action != null,
          child: Text(label),
        );
    if (_selected.isNotEmpty) return const [];
    return [
      IconButton(
        tooltip: strings.upload,
        icon: const Icon(Icons.upload_outlined),
        onPressed: _connected ? _pickUpload : null,
      ),
      PopupMenuButton<VoidCallback>(
        tooltip: strings.create,
        icon: const Icon(Icons.add),
        onSelected: (action) => action(),
        itemBuilder: (_) => [
          item(strings.newFile, _enabled ? () => _guard(_newFile) : null),
          item(strings.newFolder, listing.onNewFolder),
          if (_platform?.chooseDirectory != null)
            item(
              strings.uploadFolder,
              _connected ? () => _guard(_uploadFolder) : null,
            ),
        ],
      ),
      PopupMenuButton<VoidCallback>(
        tooltip: strings.menu2,
        onSelected: (action) => action(),
        itemBuilder: (_) => [
          item(
            _connected ? strings.refresh : strings.reconnect,
            listing.onRefresh,
          ),
          item(strings.back, listing.onBack),
          item(strings.forward, listing.onForward),
          item(
            strings.transferQueue,
            () => FileQueuePanel.show(context, _queue, _retryJob),
          ),
          if (_clipboard.isEmpty && _platform?.readLocalFiles != null)
            item(strings.paste, listing.onPaste),
        ],
      ),
    ];
  }

  Widget _mobileSelectionBar(FileBrowserListing listing) {
    final strings = context.l10n;
    final locked = _selected.any(_locked);
    final unsupported =
        _platform?.chooseDirectory == null &&
        (_selected.length > 1 ||
            _selected.any((entry) => entry.attr.isDirectory));
    Widget action(
      String label,
      IconData icon,
      ValueChanged<List<SftpName>>? run, {
      bool unavailable = false,
      bool destructive = false,
    }) {
      final colors = Theme.of(context).colorScheme;
      final button = TextButton(
        style: TextButton.styleFrom(
          foregroundColor: destructive ? colors.error : colors.onSurface,
        ),
        onPressed: unavailable || run == null
            ? null
            : () => run(List.of(_selected)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon),
            Text(label, textAlign: TextAlign.center),
          ],
        ),
      );
      return Expanded(
        child: !unavailable
            ? button
            : Tooltip(
                message: strings.downloadSingleOnly,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _notice(strings.downloadSingleOnly),
                  child: AbsorbPointer(child: button),
                ),
              ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        action(
          strings.download,
          Icons.download_outlined,
          listing.onDownloadMany,
          unavailable: unsupported,
        ),
        action(strings.copy2, Icons.copy_outlined, listing.onCopy),
        action(
          strings.move2,
          Icons.drive_file_move_outline,
          locked ? null : listing.onMove,
        ),
        action(
          strings.delete,
          Icons.delete_outline,
          locked ? null : listing.onDeleteMany,
          destructive: true,
        ),
      ],
    );
  }

  Widget _mobilePath() {
    final style = Theme.of(context).textTheme.titleSmall!;
    return TextButton(
      onPressed: _showMobileLocations,
      child: Row(
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final painter = TextPainter(
                  textDirection: Directionality.of(context),
                  textScaler: MediaQuery.textScalerOf(context),
                  maxLines: 1,
                );
                var label = _path;
                var slash = 0;
                while (true) {
                  painter.text = TextSpan(text: label, style: style);
                  painter.layout();
                  if (painter.width <= constraints.maxWidth) break;
                  slash = _path.indexOf('/', slash + 1);
                  if (slash < 0) break;
                  label = '…${_path.substring(slash)}';
                }
                painter.dispose();
                return Text(
                  label,
                  semanticsLabel: _path,
                  style: style,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                );
              },
            ),
          ),
          const Icon(Icons.expand_more, size: 18),
        ],
      ),
    );
  }

  Future<void> _showMobileLocations() async {
    final path = _path;
    final ancestors = <String>[];
    for (var part = path; part != '/';) {
      part = _parent(part);
      ancestors.add(part);
    }
    await showTildeSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, refresh) {
          void navigate(String path) {
            Navigator.of(sheet).pop();
            _navigate(path);
          }

          return SafeArea(
            child: ListView(
              shrinkWrap: true,
              children: [
                ListTile(
                  title: SelectableText(path),
                  trailing: IconButton(
                    tooltip: context.l10n.remoteFolderPath,
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: () {
                      Navigator.of(sheet).pop();
                      _editAddress();
                    },
                  ),
                ),
                for (final ancestor in ancestors.reversed)
                  ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(
                      ancestor,
                      style: const TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontFamilyFallback: tildeMonoFallback,
                      ),
                    ),
                    onTap: _connected ? () => navigate(ancestor) : null,
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: _locations(
                    navigate,
                    afterBookmark: () => refresh(() {}),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _cancelConnection() async {
    ++_connectGeneration;
    ++_request;
    _connecting = null;
    final connection = _connection;
    setState(() {
      _connection = null;
      _leaving = true;
      _loading = false;
      _error = null;
    });
    await connection?.dispose();
  }

  Widget _connectionView() {
    final record = _connection?.record ?? <String, dynamic>{};
    final phase = record['connectionPhase'] as String? ?? 'server';
    final failed = _error != null;
    final pointer = tildePointer(context);
    final prompts = _connection?.prompts ?? [];
    final title = _leaving
        ? context.l10n.connectionCancelled
        : failed
        ? switch (phase) {
            'hostKey' => context.l10n.couldNotVerifyServerKey,
            'authentication' => context.l10n.couldNotLogIn,
            'ready' => context.l10n.couldNotOpenFileList,
            _ => context.l10n.couldNotConnectToServer,
          }
        : context.l10n.connectingTo2((widget.host['nickname']).toString());
    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(
              title: Text(
                context.l10n.fileTransfer2(
                  (widget.host['nickname']).toString(),
                ),
              ),
            ),
      body: SafeArea(
        top: false,
        child: ConnectionStatusView(
          record: record,
          title: title,
          address:
              record['connectionHost'] as String? ??
              '${widget.host['username'] ?? ''}@${widget.host['hostname'] ?? ''}:${widget.host['port'] ?? 22}',
          finalStage: context.l10n.fileList,
          failed: failed,
          cancelled: _leaving,
          failureHint: failed
              ? switch (phase) {
                  'hostKey' =>
                    context
                        .l10n
                        .checkTheSavedServerKeyAndTheFingerprintProvided,
                  'authentication' =>
                    context.l10n.checkYourUsernameAndCredentialsIfUsingAnSsh,
                  'ready' =>
                    context.l10n.checkTheFolderPathAndPermissionsThenTryAgain,
                  _ =>
                    context.l10n.checkTheServerAddressPortAndNetworkConnection,
                }
              : null,
          prompt: prompts.isEmpty
              ? null
              : TerminalPromptSurface(
                  key: ValueKey(prompts.first['token']),
                  prompt: prompts.first,
                  onResponse: (value) async => _connection?.respond(
                    prompts.first['token'] as String,
                    value,
                  ),
                ),
          actions: [
            if (failed)
              TextButton(
                onPressed: () => showErrorDetails(
                  context,
                  _error!,
                  summary: title,
                  retry: _connect,
                ),
                child: Text(context.l10n.details),
              ),
            if (pointer && !failed && !_leaving)
              TextButton(
                onPressed: () => showErrorDetails(
                  context,
                  (record['connectionLog'] as List? ?? []).join('\n'),
                  summary: context.l10n.connectionLog,
                ),
                child: Text(context.l10n.connectionLog),
              ),
            if (!failed && !_leaving)
              TextButton(
                onPressed: _cancelConnection,
                child: Text(context.l10n.cancel),
              ),
            if (failed)
              OutlinedButton(
                onPressed: () async {
                  await Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => RecordEditor(
                        engine: widget.engine,
                        kind: RecordKind.host,
                        record:
                            widget.engine
                                .list('hosts')
                                .where((h) => h['id'] == widget.host['id'])
                                .firstOrNull ??
                            widget.host,
                      ),
                    ),
                  );
                },
                child: Text(context.l10n.editHost),
              ),
            if (failed || _leaving)
              FilledButton(
                onPressed: _connect,
                child: Text(context.l10n.retry),
              ),
          ],
        ),
      ),
    );
  }

  Widget _locations(
    void Function(String) navigate, {
    VoidCallback? afterBookmark,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          Expanded(child: Text(context.l10n.favorites)),
          IconButton(
            tooltip: context.l10n.bookmarkCurrentFolder,
            onPressed: _path.isEmpty
                ? null
                : () {
                    setState(
                      () => _favorites.contains(_path)
                          ? _favorites.remove(_path)
                          : _favorites.add(_path),
                    );
                    _saveLocations();
                    afterBookmark?.call();
                  },
            icon: Icon(
              _favorites.contains(_path) ? Icons.star : Icons.star_border,
              color: _favorites.contains(_path) ? tildeSand : null,
            ),
          ),
        ],
      ),
      for (final path in _favorites)
        ListTile(
          dense: true,
          title: Text(
            path,
            style: const TextStyle(
              fontFamily: 'JetBrainsMono',
              fontFamilyFallback: tildeMonoFallback,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          onTap: _connected ? () => navigate(path) : null,
        ),
      if (_recent.isNotEmpty)
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: Text(context.l10n.recentLocations),
          children: [
            for (final path in _recent)
              ListTile(
                dense: true,
                title: Text(
                  path,
                  style: const TextStyle(
                    fontFamily: 'JetBrainsMono',
                    fontFamilyFallback: tildeMonoFallback,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: _connected ? () => navigate(path) : null,
              ),
          ],
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    if (_path.isEmpty) return _connectionView();
    final connection = _connection, prompts = connection?.prompts ?? [];
    final directory = _path;
    final pointer = tildePointer(context);
    final windows = Theme.of(context).platform == TargetPlatform.windows;
    final colors = Theme.of(context).colorScheme;
    final listing = FileBrowserListing(
      key: _listingKey,
      searchController: _filter,
      searchFocus: _filterFocus,
      onSearch: pointer ? null : _search,
      compactNavigation: !pointer,
      showToolbar: false,
      showSelectionToolbar: false,
      onSelectionChanged: (entries) {
        if (mounted) setState(() => _selected = entries);
      },
      entries: _entries,
      path: _path,
      loading: _loading,
      onOpen: _connected ? _open : null,
      onDownload: _connected
          ? (entry) => _guard(() => _downloadMany([entry]))
          : null,
      onExport: _connected
          ? (entry, destination, control) =>
                _exportFrom(directory, entry, destination, control)
          : null,
      onRename: _enabled ? _rename : null,
      onRenameTo: _enabled ? _renameTo : null,
      onDelete: _enabled ? (entry) => _deleteMany([entry]) : null,
      onDeleteMany: _enabled ? _deleteMany : null,
      onDownloadMany: _connected
          ? (entries) => _guard(() => _downloadMany(entries))
          : null,
      onCopy: _connected ? (entries) => _guard(() => _copy(entries)) : null,
      onCut: _enabled
          ? (entries) => _guard(() => _copy(entries, cut: true))
          : null,
      onPaste:
          _enabled &&
              (_clipboard.isNotEmpty || _platform?.readLocalFiles != null)
          ? () => unawaited(_guard(_paste))
          : null,
      onMove: _enabled ? (entries) => _guard(() => _moveMany(entries)) : null,
      onPermissions: _enabled ? _permissions : null,
      isLocked: _locked,
      onDropInto: _connected
          ? (entry, paths) =>
                _uploadPaths(paths, remoteChild(directory, entry.filename))
          : null,
      locations: _locations(_navigate),
      onBack: _connected && _historyIndex > 0
          ? () => _navigate(
              _history[_historyIndex - 1],
              record: false,
              historyIndex: _historyIndex - 1,
            )
          : null,
      onForward: _connected && _historyIndex + 1 < _history.length
          ? () => _navigate(
              _history[_historyIndex + 1],
              record: false,
              historyIndex: _historyIndex + 1,
            )
          : null,
      onUp: () => _navigate(_parent(_path)),
      onRefresh: _connected ? () => _navigate(_path, record: false) : _connect,
      onAddress: _editAddress,
      onNewFolder: _enabled ? _createDirectory : null,
    );
    final hasSearch = _searching || _filter.text.isNotEmpty;
    final unwindNavigation =
        !pointer &&
        (_selected.isNotEmpty ||
            _editingAddress ||
            hasSearch ||
            listing.onBack != null);
    return PopScope(
      canPop:
          widget.embedded ||
          (!unwindNavigation && !_queue.busy && _operationControl == null),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (!pointer && _selected.isNotEmpty) {
          _listingKey.currentState?.clearSelection();
        } else if (!pointer && _editingAddress) {
          setState(() => _editingAddress = false);
        } else if (!pointer && hasSearch) {
          _closeSearch();
        } else if (!pointer && listing.onBack != null) {
          listing.onBack!();
        } else {
          unawaited(_cancelAndLeave());
        }
      },
      child: Scaffold(
        appBar: widget.embedded && pointer
            ? null
            : AppBar(
                automaticallyImplyLeading: !widget.embedded,
                leading: !pointer && _selected.isNotEmpty
                    ? IconButton(
                        tooltip: context.l10n.clearSelection,
                        onPressed: () =>
                            _listingKey.currentState?.clearSelection(),
                        icon: const Icon(Icons.close),
                      )
                    : null,
                title: Text(
                  !pointer && _selected.isNotEmpty
                      ? context.l10n.selected(_selected.length.toString())
                      : !pointer
                      ? widget.host['nickname'].toString()
                      : context.l10n.fileTransfer2(
                          widget.host['nickname'].toString(),
                        ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                actions: pointer ? null : _mobileActions(listing),
              ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: pointer ? 12 : 4,
                  vertical: pointer ? 8 : 0,
                ),
                child: Row(
                  children: [
                    if (pointer)
                      IconButton(
                        tooltip: context.l10n.back,
                        onPressed: _connected && _historyIndex > 0
                            ? () => _navigate(
                                _history[_historyIndex - 1],
                                record: false,
                                historyIndex: _historyIndex - 1,
                              )
                            : null,
                        icon: const Icon(Icons.arrow_back),
                      ),
                    if (pointer)
                      IconButton(
                        tooltip: context.l10n.forward,
                        onPressed:
                            _connected && _historyIndex + 1 < _history.length
                            ? () => _navigate(
                                _history[_historyIndex + 1],
                                record: false,
                                historyIndex: _historyIndex + 1,
                              )
                            : null,
                        icon: const Icon(Icons.arrow_forward),
                      ),
                    IconButton(
                      tooltip: context.l10n.parentFolder,
                      onPressed: _connected && _path != '/'
                          ? () => _navigate(_parent(_path))
                          : null,
                      icon: const Icon(Icons.arrow_upward),
                    ),
                    Expanded(
                      child:
                          !pointer &&
                              !_editingAddress &&
                              (_searching || _filter.text.isNotEmpty)
                          ? TextField(
                              controller: _filter,
                              focusNode: _filterFocus,
                              onChanged: (_) =>
                                  _listingKey.currentState?.filterChanged(),
                              decoration: InputDecoration(
                                isDense: true,
                                hintText: context.l10n.findInCurrentFolder,
                                suffixIcon: IconButton(
                                  tooltip: context.l10n.clearSearch,
                                  icon: const Icon(Icons.close),
                                  onPressed: _closeSearch,
                                ),
                              ),
                            )
                          : !pointer && !_editingAddress
                          ? _mobilePath()
                          : Material(
                              key: const ValueKey('file-path-field'),
                              color: windows && !_editingAddress
                                  ? colors.surfaceContainerHigh
                                  : Colors.transparent,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                                side: windows || _editingAddress
                                    ? BorderSide.none
                                    : BorderSide(color: colors.outlineVariant),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: _editingAddress
                                        ? CallbackShortcuts(
                                            bindings: {
                                              const SingleActivator(
                                                LogicalKeyboardKey.escape,
                                              ): () => setState(
                                                () => _editingAddress = false,
                                              ),
                                            },
                                            child: TextField(
                                              controller: _address,
                                              focusNode: _addressFocus,
                                              onSubmitted: (path) {
                                                setState(
                                                  () => _editingAddress = false,
                                                );
                                                _navigate(path);
                                              },
                                              onTapOutside: (_) => setState(
                                                () => _editingAddress = false,
                                              ),
                                              style: const TextStyle(
                                                fontFamily: tildeMono,
                                                fontFamilyFallback:
                                                    tildeMonoFallback,
                                              ),
                                              decoration: tildeToolbarInput(
                                                context,
                                                InputDecoration(
                                                  isDense: true,
                                                  hintText: context
                                                      .l10n
                                                      .remoteFolderPath,
                                                ),
                                              ),
                                            ),
                                          )
                                        : InkWell(
                                            onTap: _editAddress,
                                            hoverColor: windows
                                                ? colors.surfaceContainerHighest
                                                : null,
                                            borderRadius: BorderRadius.circular(
                                              8,
                                            ),
                                            child: SizedBox(
                                              height: tildePointer(context)
                                                  ? 36
                                                  : 44,
                                              child: SingleChildScrollView(
                                                scrollDirection:
                                                    Axis.horizontal,
                                                reverse: !pointer,
                                                child: Row(
                                                  children: [
                                                    TextButton(
                                                      style: TextButton.styleFrom(
                                                        minimumSize: Size(
                                                          0,
                                                          pointer ? 36 : 44,
                                                        ),
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 4,
                                                            ),
                                                      ),
                                                      onPressed: () =>
                                                          _navigate('/'),
                                                      child: const Text('/'),
                                                    ),
                                                    for (
                                                      var index = 0;
                                                      index <
                                                          _path
                                                              .split('/')
                                                              .where(
                                                                (part) => part
                                                                    .isNotEmpty,
                                                              )
                                                              .length;
                                                      index++
                                                    )
                                                      TextButton(
                                                        style: TextButton.styleFrom(
                                                          minimumSize: Size(
                                                            0,
                                                            pointer ? 36 : 44,
                                                          ),
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 4,
                                                              ),
                                                        ),
                                                        onPressed: () => _navigate(
                                                          '/${_path.split('/').where((part) => part.isNotEmpty).take(index + 1).join('/')}',
                                                        ),
                                                        child: Text(
                                                          '${_path.split('/').where((part) => part.isNotEmpty).elementAt(index)} /',
                                                        ),
                                                      ),
                                                    if (pointer)
                                                      const SizedBox(width: 32),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                  ),
                                  if (pointer) ...[
                                    IconButton(
                                      tooltip:
                                          context.l10n.bookmarkCurrentFolder,
                                      icon: Icon(
                                        _favorites.contains(_path)
                                            ? Icons.star
                                            : Icons.star_border,
                                      ),
                                      onPressed: () {
                                        setState(
                                          () => _favorites.contains(_path)
                                              ? _favorites.remove(_path)
                                              : _favorites.add(_path),
                                        );
                                        _saveLocations();
                                      },
                                    ),
                                    PopupMenuButton<String>(
                                      tooltip: context
                                          .l10n
                                          .bookmarksAndRecentLocations,
                                      icon: const Icon(Icons.history),
                                      onSelected: _connected
                                          ? (path) => _navigate(path)
                                          : null,
                                      itemBuilder: (_) => [
                                        if (_favorites.isNotEmpty)
                                          PopupMenuItem<String>(
                                            enabled: false,
                                            child: Text(context.l10n.favorites),
                                          ),
                                        for (final path in _favorites)
                                          PopupMenuItem(
                                            value: path,
                                            child: Text(
                                              path,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        if (_recent.isNotEmpty)
                                          PopupMenuItem<String>(
                                            enabled: false,
                                            child: Text(
                                              context.l10n.recentLocations,
                                            ),
                                          ),
                                        for (final path in _recent)
                                          PopupMenuItem(
                                            value: path,
                                            child: Text(
                                              path,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                            ),
                    ),
                    if (!pointer) ...[
                      if (!hasSearch)
                        IconButton(
                          tooltip: context.l10n.findInCurrentFolder,
                          icon: const Icon(Icons.search),
                          onPressed: _search,
                        ),
                      IconButton(
                        tooltip: context.l10n.view,
                        icon: const Icon(Icons.tune),
                        onPressed: () =>
                            _listingKey.currentState?.showViewMenu(context),
                      ),
                    ],
                    if (pointer)
                      IconButton(
                        tooltip: _connected
                            ? context.l10n.refresh
                            : context.l10n.reconnect,
                        onPressed: _connected
                            ? () => _navigate(_path, record: false)
                            : _connecting == null
                            ? _connect
                            : null,
                        icon: const Icon(Icons.refresh),
                      ),
                  ],
                ),
              ),
              if (!_connected &&
                  !_opening &&
                  (pointer ||
                      !_queue.jobs.any(
                        (job) =>
                            job.state == FileJobState.failed && job.retryable,
                      )))
                ListTile(
                  dense: true,
                  title: Text(context.l10n.serverConnectionLost),
                  trailing: TextButton(
                    onPressed: _connect,
                    child: Text(context.l10n.reconnect),
                  ),
                  onTap: _error == null
                      ? null
                      : () => showErrorDetails(context, _error!),
                ),
              if (!pointer && _clipboard.isNotEmpty && _selected.isEmpty)
                Row(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Icon(
                        _cut ? Icons.content_cut : Icons.copy_outlined,
                      ),
                    ),
                    Expanded(
                      child: Text(context.l10n.items(_clipboard.length)),
                    ),
                    TextButton(
                      onPressed: listing.onPaste,
                      child: Text(context.l10n.pasteHere),
                    ),
                    IconButton(
                      tooltip: context.l10n.cancel,
                      icon: const Icon(Icons.close),
                      onPressed: () => setState(() {
                        _clipboard = [];
                        _cut = false;
                      }),
                    ),
                  ],
                ),
              if (pointer)
                LayoutBuilder(
                  builder: (context, constraints) => SizedBox(
                    height:
                        (MediaQuery.textScalerOf(context).scale(14) * 1.4 + 16)
                            .clamp(44, double.infinity),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: constraints.maxWidth.clamp(
                          760 * MediaQuery.textScalerOf(context).scale(14) / 14,
                          double.infinity,
                        ),
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: pointer ? 12 : 16,
                          ),
                          child: Row(
                            children: [
                              if (_selected.isEmpty)
                                ..._normalActions()
                              else ...[
                                Text(
                                  context.l10n.selected(
                                    (_selected.length).toString(),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                ..._selectionActions(),
                                IconButton(
                                  tooltip: context.l10n.clearSelection,
                                  onPressed: () => _listingKey.currentState
                                      ?.clearSelection(),
                                  icon: const Icon(Icons.close),
                                ),
                              ],
                              const Spacer(),
                              SizedBox(
                                width: 220,
                                child: TextField(
                                  controller: _filter,
                                  focusNode: _filterFocus,
                                  onChanged: (_) =>
                                      _listingKey.currentState?.filterChanged(),
                                  decoration: tildeToolbarInput(
                                    context,
                                    InputDecoration(
                                      prefixIcon: Icon(Icons.search, size: 18),
                                      hintText:
                                          context.l10n.findInCurrentFolder,
                                      isDense: true,
                                    ),
                                  ),
                                ),
                              ),
                              Builder(
                                builder: (anchor) => TextButton.icon(
                                  onPressed: () => _listingKey.currentState
                                      ?.showViewMenu(anchor),
                                  icon: const Icon(Icons.tune, size: 18),
                                  label: Text(context.l10n.view),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (_loading || _operationControl != null)
                const LinearProgressIndicator(),
              if (prompts.isNotEmpty)
                TerminalPromptSurface(
                  key: ValueKey(prompts.first['token']),
                  prompt: prompts.first,
                  onResponse: (value) async {
                    connection!.respond(
                      prompts.first['token'] as String,
                      value,
                    );
                  },
                ),
              if (connection?.connecting == true && prompts.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    (connection!.record['connectionLog'] as List? ?? []).join(
                      '\n',
                    ),
                  ),
                ),
              Expanded(
                child:
                    _platform?.targetDropBuilder?.call(
                      listing,
                      _connected
                          ? (paths) => _uploadPaths(paths, directory)
                          : null,
                      directory,
                    ) ??
                    _platform?.dropBuilder(
                      listing,
                      _connected
                          ? (paths) => _uploadPaths(paths, directory)
                          : null,
                    ) ??
                    listing,
              ),
              if (!pointer && _selected.isNotEmpty)
                _mobileSelectionBar(listing),
              FileQueuePanel(
                connected: _connected,
                queue: _queue,
                onRetry: _retryJob,
              ),
              if (_error != null && _connected && !pointer)
                ListTile(
                  dense: true,
                  title: Text(
                    _error!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  leading: Icon(
                    Icons.error_outline,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  onTap: () => showErrorDetails(context, _error!),
                  trailing: IconButton(
                    tooltip: context.l10n.close2,
                    icon: const Icon(Icons.close),
                    onPressed: () => setState(() => _error = null),
                  ),
                ),
              if (_error != null && _connected && pointer)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 80),
                  child: SingleChildScrollView(
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: SelectableText(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  ),
                ),
              if (pointer && _status.isNotEmpty)
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _status,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
