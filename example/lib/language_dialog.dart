import 'package:material_ui/material_ui.dart';

import 'languages.dart';

/// A language and the model file that recognizes it.
typedef LanguageChoice = ({String model, String code});

/// A searchable list of [choices]; null when dismissed.
Future<LanguageChoice?> showLanguageDialog(
  BuildContext context,
  List<LanguageChoice> choices,
) {
  final sorted = [...choices]
    ..sort((a, b) => languageLabel(a.code).compareTo(languageLabel(b.code)));
  var query = '';
  return showDialog<LanguageChoice>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) {
        final found = [
          for (final choice in sorted)
            if (languageLabel(choice.code).toLowerCase().contains(query))
              choice,
        ];
        return Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480, maxHeight: 640),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: TextField(
                    key: const Key('languageSearch'),
                    decoration: const InputDecoration(
                      labelText: 'Search languages',
                      prefixIcon: Icon(Icons.search),
                    ),
                    onChanged: (text) =>
                        setState(() => query = text.trim().toLowerCase()),
                  ),
                ),
                Expanded(
                  child: ListView.builder(
                    itemCount: found.length,
                    itemBuilder: (context, i) => ListTile(
                      key: Key('${found[i].code} ${found[i].model}'),
                      title: Text(languageLabel(found[i].code)),
                      subtitle: Text(found[i].model),
                      onTap: () => Navigator.pop(context, found[i]),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}
