import 'dart:convert';
import 'dart:io' as io;

import 'package:file/file.dart' as pf;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// The cache manager streams each new response to a fresh UUID file, then
/// commits its name to SQLite. Remove that file if the body stream fails.
class ImageCacheFiles implements FileSystem {
  ImageCacheFiles(this.base);
  final FileSystem base;

  @override
  Future<pf.File> createFile(String name) async =>
      _DownloadFile(await base.createFile(name));
}

class _DownloadFile extends pf.ForwardingFileSystemEntity<pf.File, io.File>
    with pf.ForwardingFile {
  _DownloadFile(this.delegate);
  @override
  final pf.File delegate;
  @override
  pf.FileSystem get fileSystem => delegate.fileSystem;
  @override
  pf.Directory wrapDirectory(io.Directory d) => fileSystem.directory(d.path);
  @override
  pf.Link wrapLink(io.Link link) => fileSystem.link(link.path);
  @override
  pf.File wrapFile(io.File file) => _DownloadFile(fileSystem.file(file.path));

  @override
  io.IOSink openWrite({
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
  }) => _DownloadSink(
    delegate,
    delegate.openWrite(mode: mode, encoding: encoding),
  );
}

class _DownloadSink implements io.IOSink {
  _DownloadSink(this.file, this.sink);
  final pf.File file;
  final io.IOSink sink;
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    try {
      await sink.addStream(stream);
    } catch (_) {
      try {
        await sink.close();
      } finally {
        if (await file.exists()) await file.delete();
      }
      rethrow;
    }
  }

  @override
  Future<void> close() async {
    try {
      await sink.close();
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  @override
  Future<void> get done => sink.done;
  @override
  Future<void> flush() => sink.flush();
  @override
  Encoding get encoding => sink.encoding;
  @override
  set encoding(Encoding value) => sink.encoding = value;
  @override
  void add(List<int> data) => sink.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      sink.addError(error, stackTrace);
  @override
  void write(Object? obj) => sink.write(obj);
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      sink.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => sink.writeCharCode(charCode);
  @override
  void writeln([Object? obj = '']) => sink.writeln(obj);
}

final _cacheFilename = RegExp(
  r'^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}(?:\.[a-zA-Z0-9]+)?$',
);

Future<int> sweepOrphanImages(
  io.Directory directory,
  Set<String> indexed,
  DateTime cutoff,
) async {
  var removed = 0;
  await for (final entry in directory.list(followLinks: false)) {
    if (entry is! io.File) continue;
    final name = entry.uri.pathSegments.last;
    if (!_cacheFilename.hasMatch(name) || indexed.contains(name)) continue;
    try {
      final stat = await entry.stat();
      if (stat.type == io.FileSystemEntityType.file &&
          stat.modified.isBefore(cutoff)) {
        await entry.delete();
        removed++;
      }
    } on io.PathNotFoundException {
      // Normal eviction may already have removed it.
    }
  }
  return removed;
}
