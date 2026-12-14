// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0

import 'package:dartssh2/dartssh2.dart';
import 'transfer.dart';
import '../l10n/strings.dart';

String? remoteNameError(String? name) {
  if (name == null || name.trim().isEmpty) return deviceStrings.enterAName;
  if (name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains(r'\') ||
      name.contains('\x00')) {
    return deviceStrings.namesCannotContainPathSeparatorsOrBeOr;
  }
  return null;
}

enum DeleteStatus { deleted, remaining, changed, added, failed }

class DeletePlan {
  final allowed = <String, SftpFileAttrs>{};
  final deleted = <String>{};
  final excluded = <String>{};
  final status = <String, DeleteStatus>{};
  String? failedPath;
  int get remaining => status.values
      .where((v) => v == DeleteStatus.remaining || v == DeleteStatus.failed)
      .length;
}

class SftpFileOperations {
  SftpFileOperations(this.files);
  final SftpClient files;
  static const _timeout = Duration(seconds: 30);

  String _namedPath(String directory, String name) {
    final error = remoteNameError(name);
    if (error != null) throw ArgumentError(error);
    return remoteChild(directory, name);
  }

  Future<void> _ensureAvailable(String path) async {
    try {
      await files.stat(path, followLink: false).timeout(_timeout);
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) return;
      rethrow;
    }
    throw StateError(deviceStrings.aFileOrFolderWithTheSameNameAlready);
  }

  Future<void> rename(String directory, String oldName, String newName) async {
    if (oldName == newName) return;
    final destination = _namedPath(directory, newName);
    await _ensureAvailable(destination);
    await files
        .rename(remoteChild(directory, oldName), destination, overwrite: false)
        .timeout(_timeout);
  }

  Future<void> move(String source, String destination) async {
    if (destination == source || destination.startsWith('$source/')) {
      throw StateError(
        deviceStrings.cannotMoveAFolderIntoItselfOrItsDescendants,
      );
    }
    await _ensureAvailable(destination);
    await files.rename(source, destination, overwrite: false).timeout(_timeout);
  }

  Future<void> createDirectory(String directory, String name) async {
    final path = _namedPath(directory, name);
    await _ensureAvailable(path);
    await files.mkdir(path).timeout(_timeout);
  }

  Future<int> inspectDelete(String path, DeletePlan plan) async {
    if (path.isEmpty || path == '/') {
      throw ArgumentError(deviceStrings.cannotDeleteTheRootFolder);
    }
    final attr = await files.stat(path, followLink: false).timeout(_timeout);
    plan.allowed[path] = attr;
    var count = 1;
    if (attr.isDirectory && !attr.isSymbolicLink) {
      for (final child in await _children(path)) {
        count += await inspectDelete(child, plan);
      }
    }
    return count;
  }

  Future<List<String>> _children(String path) async => [
    for (final e in await files.listdir(path).timeout(_timeout))
      if (e.filename != '.' && e.filename != '..')
        remoteChild(path, e.filename),
  ];

  Future<int> delete(
    String path, {
    required TransferControl control,
    DeletePlan? allowed,
    bool reviewOnly = false,
    void Function(int)? onDeleted,
  }) async {
    final plan = allowed ?? DeletePlan();
    if (allowed == null) await inspectDelete(path, plan);
    final before = plan.deleted.length;
    Future<bool> visit(String name) async {
      await control.ready;
      final original = plan.allowed[name];
      if (original == null || plan.deleted.contains(name)) {
        plan.status[name] = DeleteStatus.added;
        return false;
      }
      try {
        final current = await files
            .stat(name, followLink: false)
            .timeout(_timeout);
        control.check();
        final folder = current.isDirectory && !current.isSymbolicLink;
        if (plan.excluded.contains(name) ||
            original.mode?.type != current.mode?.type ||
            (!folder &&
                (original.size != current.size ||
                    original.modifyTime != current.modifyTime))) {
          plan.excluded.add(name);
          plan.status[name] = DeleteStatus.changed;
          return false;
        }
        if (folder) {
          var empty = true;
          for (final child in await _children(name)) {
            if (!await visit(child)) empty = false;
          }
          if (!empty) {
            plan.status[name] = DeleteStatus.changed;
            return false;
          }
        }
        if (reviewOnly) {
          plan.status[name] = name == plan.failedPath
              ? DeleteStatus.failed
              : DeleteStatus.remaining;
          return true;
        }
        await control.ready;
        if (folder) {
          // Never recurse into newly arrived children. SFTP rmdir only accepts empty directories.
          if ((await _children(name)).isNotEmpty) {
            plan.status[name] = DeleteStatus.changed;
            return false;
          }
          control.check();
          await files.rmdir(name).timeout(_timeout);
        } else {
          await files.remove(name).timeout(_timeout);
        }
        plan.deleted.add(name);
        plan.status[name] = DeleteStatus.deleted;
        onDeleted?.call(plan.deleted.length - before);
        return true;
      } on SftpStatusError catch (error) {
        if (error.code != SftpStatusCode.noSuchFile) {
          if (!reviewOnly) plan.failedPath ??= name;
          rethrow;
        }
        plan.excluded.add(name);
        plan.status[name] = DeleteStatus.changed;
        return true;
      } catch (_) {
        if (!reviewOnly) plan.failedPath ??= name;
        rethrow;
      }
    }

    if (path.isEmpty || path == '/') {
      throw ArgumentError(deviceStrings.cannotDeleteTheRootFolder);
    }
    if (!plan.deleted.contains(path)) await visit(path);
    return plan.deleted.length - before;
  }
}

String remotePermissions(int? mode) {
  if (mode == null) return '—';
  final bits = [
    for (var bit = 8; bit >= 0; bit--)
      (mode & (1 << bit)) != 0 ? 'rwx'[(8 - bit) % 3] : '-',
  ];
  if ((mode & 0x800) != 0) bits[2] = bits[2] == 'x' ? 's' : 'S';
  if ((mode & 0x400) != 0) bits[5] = bits[5] == 'x' ? 's' : 'S';
  if ((mode & 0x200) != 0) bits[8] = bits[8] == 'x' ? 't' : 'T';
  return bits.join();
}
