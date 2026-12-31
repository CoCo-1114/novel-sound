import 'package:material_ui/material_ui.dart';

import '../copyable_text.dart';
import '../home/home_design.dart';

/// Read-only preview shared by search and source switching.
class LegadoChapterPreviewText extends StatelessWidget {
  const LegadoChapterPreviewText({
    super.key,
    required this.paragraphs,
    this.matchedParagraph,
  });

  final List<String> paragraphs;
  final int? matchedParagraph;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final match = matchedParagraph;
    final start = match != null && match >= 0 && match < paragraphs.length
        ? match
        : 0;
    const center = ValueKey('legado-preview-start');
    Widget paragraph(int index) => Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 20),
      color: index == match ? palette.soft : null,
      child: CopyableText(
        paragraphs[index],
        style: Theme.of(
          context,
        ).textTheme.bodyLarge?.copyWith(height: 1.75, color: palette.ink),
      ),
    );
    return CustomScrollView(
      key: const ValueKey('legado-chapter-preview'),
      primary: false,
      center: center,
      slivers: [
        if (start > 0)
          SliverList.builder(
            itemCount: start,
            itemBuilder: (_, i) => paragraph(start - i - 1),
          ),
        SliverList.builder(
          key: center,
          itemCount: paragraphs.length - start,
          itemBuilder: (_, i) => paragraph(start + i),
        ),
      ],
    );
  }
}
