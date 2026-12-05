import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../home/home_design.dart';
import '../home/home_shelf.dart';

/// 经典搜索页的横向分类栏，右边缘渐隐。
class ClassicSearchScopeBar extends StatefulWidget {
  static const double fadeWidth = 24;
  static const _chipDensity = VisualDensity.compact;

  static double chipHeightFor(BuildContext context) =>
      math.max(28, MediaQuery.textScalerOf(context).scale(13) * 1.4 + 8);

  final List<String> categories;
  final int selectedIndex;
  final ValueChanged<int> onSelectCategory;

  const ClassicSearchScopeBar({
    super.key,
    required this.categories,
    required this.selectedIndex,
    required this.onSelectCategory,
  });

  /// 范围条高度：48dp 起，随字体缩放长大（与首页顶栏同一口径）。
  static double heightFor(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final scale = scaler.scale(13) / 13;
    return math.max(48, 48 + (scale - 1).clamp(0.0, 2.0) * 16);
  }

  @override
  State<ClassicSearchScopeBar> createState() => _ClassicSearchScopeBarState();
}

class _ClassicSearchScopeBarState extends State<ClassicSearchScopeBar> {
  final _selectedChip = GlobalKey();

  @override
  void initState() {
    super.initState();
    _revealSelection();
  }

  @override
  void didUpdateWidget(ClassicSearchScopeBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex) _revealSelection();
  }

  void _revealSelection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final chip = _selectedChip.currentContext;
      if (chip == null) return;
      final scrollable = Scrollable.of(chip);
      scrollable.position.ensureVisible(
        chip.findRenderObject()!,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final height = ClassicSearchScopeBar.heightFor(context);
    return SizedBox(height: height, child: _categories(palette));
  }

  Widget _categories(HomePalette palette) {
    final list = SingleChildScrollView(
      key: const Key('search-category-tabs'),
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(
        left: homeGutter - 4,
        right: ClassicSearchScopeBar.fadeWidth,
      ),
      child: Row(
        children: [
          for (var index = 0; index < widget.categories.length; index++)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Center(child: _chip(context, palette, index)),
            ),
        ],
      ),
    );
    const fadeWidth = ClassicSearchScopeBar.fadeWidth;
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) {
        final fadeStart = bounds.width > fadeWidth
            ? (bounds.width - fadeWidth) / bounds.width
            : 1.0;
        return LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: const [Colors.black, Colors.black, Colors.transparent],
          stops: [0, fadeStart, 1],
        ).createShader(bounds);
      },
      child: list,
    );
  }

  Widget _chip(BuildContext context, HomePalette palette, int index) {
    final category = widget.categories[index];
    final isSelected = index == widget.selectedIndex;
    // ChoiceChip applies half the density adjustment to its laid-out label.
    final labelHeight =
        ClassicSearchScopeBar.chipHeightFor(context) -
        ClassicSearchScopeBar._chipDensity.baseSizeAdjustment.dy / 2;
    return ChoiceChip(
      key: isSelected ? _selectedChip : null,
      label: SizedBox(
        height: labelHeight,
        child: Center(widthFactor: 1, child: Text(category)),
      ),
      selected: isSelected,
      onSelected: (_) => widget.onSelectCategory(index),
      showCheckmark: false,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: ClassicSearchScopeBar._chipDensity,
      shape: const StadiumBorder(),
      side: BorderSide.none,
      backgroundColor: palette.soft,
      selectedColor: palette.ink,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      labelPadding: const EdgeInsets.symmetric(horizontal: 8),
      labelStyle: TextStyle(
        fontSize: 13,
        fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
        color: isSelected ? palette.canvas : palette.ink,
      ),
    );
  }
}
