import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../home/home_design.dart';
import '../home/home_shelf.dart';

/// 经典搜索页的横向分类栏，右边缘渐隐。
class ClassicSearchScopeBar extends StatelessWidget {
  static const double fadeWidth = 24;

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
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final height = heightFor(context);
    return SizedBox(height: height, child: _categories(palette));
  }

  Widget _categories(HomePalette palette) {
    final list = ListView(
      key: const Key('search-category-tabs'),
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(
        left: homeGutter - 4,
        right: homeGutter - 8,
      ),
      children: [
        for (var index = 0; index < categories.length; index++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Center(child: _chip(palette, index)),
          ),
      ],
    );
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

  Widget _chip(HomePalette palette, int index) {
    final category = categories[index];
    final isSelected = index == selectedIndex;
    return ChoiceChip(
      label: Text(category),
      selected: isSelected,
      onSelected: (_) => onSelectCategory(index),
      showCheckmark: false,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      shape: const StadiumBorder(),
      side: BorderSide.none,
      backgroundColor: palette.soft,
      selectedColor: palette.ink,
      labelPadding: const EdgeInsets.symmetric(horizontal: 8),
      labelStyle: TextStyle(
        fontSize: 13,
        fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
        color: isSelected ? palette.canvas : palette.ink,
      ),
    );
  }
}
