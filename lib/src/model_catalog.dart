part 'model_catalog.g.dart';

enum ModelKind {
  /// Speech recognition (.tzf).
  speech,

  /// Voice activity detection (silero_vad.onnx). Every recognition needs it.
  vad,

  /// Line and paragraph breaks (tinypar.tpar). Optional.
  paragraphs,

  /// Spoken language identification (tinylid.bin). Optional.
  languageId,
}

/// An official model file.
class ModelFile {
  const ModelFile({
    required this.name,
    required this.kind,
    required this.languages,
    required this.downloadBytes,
    required this.sha256,
  });

  /// File name on disk, uncompressed: "zh.tzf". The download is "$name.gz".
  final String name;
  final ModelKind kind;

  /// Codes to pass as `language`. Empty unless [kind] is [ModelKind.speech].
  final List<String> languages;

  /// Size of the compressed download.
  final int downloadBytes;

  /// Of the compressed download.
  final String sha256;
}

/// The official models of https://huggingface.co/TelegramMessenger/TinyASR,
/// pinned to one revision.
abstract final class ModelCatalog {
  /// Where "$name.gz" files are downloaded from by default.
  static final Uri baseUrl = Uri.parse(
    'https://huggingface.co/TelegramMessenger/TinyASR/resolve/'
    '7a22af6ecb5b28aab96afb92be6b528b079a4d7d/models/',
  );

  static const List<ModelFile> speech = _speech;
  static const ModelFile vad = _vad;
  static const ModelFile paragraphs = _paragraphs;
  static const ModelFile languageId = _languageId;

  static const List<ModelFile> all = [...speech, vad, paragraphs, languageId];

  /// The speech models that recognize [language], e.g. "en" or "zh-Hans".
  static List<ModelFile> forLanguage(String language) => [
    for (final model in speech)
      if (model.languages.contains(language)) model,
  ];
}
