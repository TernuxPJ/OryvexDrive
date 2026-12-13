import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Native Win32 `DATA_BLOB` structure used by `CryptProtectData` / `CryptUnprotectData`.
final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;

  external Pointer<Uint8> pbData;
}

typedef _CryptProtectDataNative = Int32 Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Utf16> szDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  Uint32 dwFlags,
  Pointer<_DataBlob> pDataOut,
);

typedef _CryptProtectDataDart = int Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Utf16> szDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  int dwFlags,
  Pointer<_DataBlob> pDataOut,
);

typedef _CryptUnprotectDataNative = Int32 Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Pointer<Utf16>> ppszDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  Uint32 dwFlags,
  Pointer<_DataBlob> pDataOut,
);

typedef _CryptUnprotectDataDart = int Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Pointer<Utf16>> ppszDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  int dwFlags,
  Pointer<_DataBlob> pDataOut,
);

typedef _LocalFreeNative = Pointer<Void> Function(Pointer<Void> hMem);
typedef _LocalFreeDart = Pointer<Void> Function(Pointer<Void> hMem);

/// Protects secrets at rest using Windows DPAPI (`CryptProtectData` / `CryptUnprotectData`).
///
/// Secrets protected on Windows can only be decrypted by the same Windows user account
/// on the same machine. On non-Windows platforms (e.g., unit test runners), falls back
/// to a tagged Base64 encoding so pure-Dart tests can run cleanly.
class DpapiService {
  static const int _cryptProtectUiForbidden = 0x1;
  static const String _dpapiPrefix = 'dpapi:';
  static const String _plainPrefix = 'plain:';

  _CryptProtectDataDart? _protect;
  _CryptUnprotectDataDart? _unprotect;
  _LocalFreeDart? _localFree;
  bool _initialized = false;

  void _ensureLoaded() {
    if (_initialized) return;
    _initialized = true;
    if (!Platform.isWindows) return;
    try {
      final crypt32 = DynamicLibrary.open('crypt32.dll');
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      _protect = crypt32
          .lookupFunction<_CryptProtectDataNative, _CryptProtectDataDart>(
        'CryptProtectData',
      );
      _unprotect = crypt32
          .lookupFunction<_CryptUnprotectDataNative, _CryptUnprotectDataDart>(
        'CryptUnprotectData',
      );
      _localFree = kernel32.lookupFunction<_LocalFreeNative, _LocalFreeDart>(
        'LocalFree',
      );
    } catch (_) {
      _protect = null;
      _unprotect = null;
      _localFree = null;
    }
  }

  bool get isAvailable {
    _ensureLoaded();
    return Platform.isWindows && _protect != null && _unprotect != null;
  }

  /// Encrypts [plaintext] using Windows DPAPI and returns a prefixed Base64 string.
  String protectString(String plaintext) {
    if (plaintext.isEmpty) return '';
    final bytes = Uint8List.fromList(utf8.encode(plaintext));
    if (!isAvailable) {
      return '$_plainPrefix${base64Encode(bytes)}';
    }
    final protected = protectBytes(bytes);
    return '$_dpapiPrefix${base64Encode(protected)}';
  }

  /// Decrypts a string previously produced by [protectString].
  String unprotectString(String encoded) {
    if (encoded.isEmpty) return '';
    if (encoded.startsWith(_plainPrefix)) {
      return utf8.decode(base64Decode(encoded.substring(_plainPrefix.length)));
    }
    if (encoded.startsWith(_dpapiPrefix)) {
      if (!isAvailable) return '';
      final raw = base64Decode(encoded.substring(_dpapiPrefix.length));
      final plain = unprotectBytes(Uint8List.fromList(raw));
      return utf8.decode(plain);
    }
    // Legacy unprefixed value: return as-is so migration is non-destructive.
    return encoded;
  }

  /// Encrypts raw bytes via Win32 `CryptProtectData`.
  Uint8List protectBytes(Uint8List data) {
    _ensureLoaded();
    if (!isAvailable) return Uint8List.fromList(data);

    final inPtr = calloc<Uint8>(data.length);
    final inBlob = calloc<_DataBlob>();
    final outBlob = calloc<_DataBlob>();
    final descr = 'OryvexDrive'.toNativeUtf16();

    try {
      inPtr.asTypedList(data.length).setAll(0, data);
      inBlob.ref
        ..cbData = data.length
        ..pbData = inPtr;

      final ok = _protect!(
        inBlob,
        descr,
        nullptr,
        nullptr,
        nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      if (ok == 0) {
        throw StateError('Windows DPAPI CryptProtectData failed.');
      }

      final result = Uint8List.fromList(
        outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
      );
      if (outBlob.ref.pbData != nullptr) {
        _localFree!(outBlob.ref.pbData.cast<Void>());
      }
      return result;
    } finally {
      calloc.free(inPtr);
      calloc.free(inBlob);
      calloc.free(outBlob);
      calloc.free(descr);
    }
  }

  /// Decrypts raw bytes via Win32 `CryptUnprotectData`.
  Uint8List unprotectBytes(Uint8List encrypted) {
    _ensureLoaded();
    if (!isAvailable) return Uint8List.fromList(encrypted);

    final inPtr = calloc<Uint8>(encrypted.length);
    final inBlob = calloc<_DataBlob>();
    final outBlob = calloc<_DataBlob>();

    try {
      inPtr.asTypedList(encrypted.length).setAll(0, encrypted);
      inBlob.ref
        ..cbData = encrypted.length
        ..pbData = inPtr;

      final ok = _unprotect!(
        inBlob,
        nullptr,
        nullptr,
        nullptr,
        nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      if (ok == 0) {
        throw StateError('Windows DPAPI CryptUnprotectData failed.');
      }

      final result = Uint8List.fromList(
        outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
      );
      if (outBlob.ref.pbData != nullptr) {
        _localFree!(outBlob.ref.pbData.cast<Void>());
      }
      return result;
    } finally {
      calloc.free(inPtr);
      calloc.free(inBlob);
      calloc.free(outBlob);
    }
  }
}
