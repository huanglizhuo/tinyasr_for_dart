/// A failure reported by tinyasr or by this package: a file that is not a
/// model, a language the model lacks, an unusable download.
class TinyAsrException implements Exception {
  const TinyAsrException(this.message);

  final String message;

  @override
  String toString() => 'TinyAsrException: $message';
}

/// Thrown by an operation whose [CancelToken] was cancelled.
class CancelledException implements Exception {
  const CancelledException();

  @override
  String toString() => 'CancelledException';
}

/// Cancels a download or a transcription. Use one per operation.
class CancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  /// Takes effect at the operation's next step, not immediately.
  void cancel() => _cancelled = true;

  void throwIfCancelled() {
    if (_cancelled) throw const CancelledException();
  }
}

/// A recognized word with its time in the audio.
class Word {
  const Word(this.text, this.start, this.end, {this.join = false});

  /// Includes punctuation. "\n" or "\n\n" when a paragraph model is loaded.
  final String text;
  final Duration start;
  final Duration end;

  /// True when no space goes before this word (Chinese characters, line breaks).
  final bool join;

  @override
  String toString() => '$text[$start-$end]';
}

extension WordsText on Iterable<Word> {
  /// The words as readable text, with spaces only where the language has them.
  String get text {
    final out = StringBuffer();
    var glue = true;
    for (final word in this) {
      if (!glue && !word.join) out.write(' ');
      out.write(word.text);
      glue = word.text.endsWith('\n');
    }
    return out.toString();
  }
}

/// What the speaker is likely to say: names and terms from these texts are
/// recognized more easily.
class SpeechContext {
  const SpeechContext({
    this.title,
    this.description,
    this.caption,
    this.score = 0,
  });

  /// Highest priority, e.g. a contact or chat name.
  final String? title;
  final String? description;
  final String? caption;

  /// Strength of the bias; 0 uses tinyasr's default (1.5).
  final double score;
}

/// An event of live recognition, see `SpeechStream.events`.
sealed class SpeechEvent {
  const SpeechEvent();
}

/// Final words, to append to the text so far.
class WordsCommitted extends SpeechEvent {
  const WordsCommitted(this.words);
  final List<Word> words;
}

/// Replaces all committed words of the stream. With a paragraph model loaded,
/// sent once at the end, unless the text is short (under about 300 characters).
class WordsReplaced extends SpeechEvent {
  const WordsReplaced(this.words);
  final List<Word> words;
}

/// Words that may still change. Replaces the previous partial words.
class WordsPartial extends SpeechEvent {
  const WordsPartial(this.words);
  final List<Word> words;
}

/// The speaker paused at [at]; [probability] above 0.5 means the sentence ended.
class SpeechPause extends SpeechEvent {
  const SpeechPause(this.at, this.probability);
  final Duration at;
  final double probability;

  bool get isSentenceEnd => probability > 0.5;
}

/// A language found by `LanguageDetector`.
class DetectedLanguage {
  const DetectedLanguage(this.code, this.probability);
  final String code;

  /// Among the candidates. Low when the speech is in none of them.
  final double probability;
}
