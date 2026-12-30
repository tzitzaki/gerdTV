// New, because nothing owned the rule "the chosen libmpv stays chosen": the video plugin's queryDecoders used to
// re-run NativeLibrary.ensureInitialized() without an argument, overwriting an already-chosen library path with
// media_kit's default name. Here a full path stands in for a custom library: the default lookup would answer the
// short name "libmpv.so".
// ignore_for_file: implementation_imports
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/generated/libmpv/bindings.dart';
import 'package:media_kit/src/player/native/core/native_library.dart';
import 'package:media_kit_video/src/utils/query_decoders.dart';

void main() {
  const lib = '/usr/lib/x86_64-linux-gnu/libmpv.so.2';

  test('reading the decoders keeps the chosen libmpv', () async {
    NativeLibrary.ensureInitialized(libmpv: lib);
    final mpv = MPV(DynamicLibrary.open(lib));
    final handle = mpv.mpv_create();
    mpv.mpv_initialize(handle);
    final decoders = await queryDecoders(handle.address);
    expect(decoders, isNotEmpty, reason: 'decoder-list read from the handle');
    expect(NativeLibrary.path, lib);
    mpv.mpv_terminate_destroy(handle);
  }, skip: File(lib).existsSync() ? false : 'needs the system libmpv');
}
