import 'dart:typed_data';

/// Cuts a PCM16 byte stream into whole samples: a recorder may split a sample
/// between two chunks, so the odd byte waits for the next one.
class WholeSamples {
  int? _carry;

  Uint8List add(Uint8List chunk) {
    final carry = _carry;
    final bytes = carry == null
        ? chunk
        : (Uint8List(chunk.length + 1)
            ..[0] = carry
            ..setRange(1, chunk.length + 1, chunk));
    final even = bytes.length & ~1;
    _carry = even < bytes.length ? bytes[even] : null;
    return Uint8List.sublistView(bytes, 0, even);
  }
}
