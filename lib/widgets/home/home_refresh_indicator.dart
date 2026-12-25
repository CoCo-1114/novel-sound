import 'package:material_ui/material_ui.dart';

import 'home_design.dart';

/// 首页各分类共用的下拉刷新。首屏加载和按钮重试仍使用页面内的提示。
class HomeRefreshIndicator extends StatefulWidget {
  const HomeRefreshIndicator({
    super.key,
    required this.loading,
    required this.onRefresh,
    required this.child,
  });

  final bool loading;
  final Future<void> Function() onRefresh;
  final Widget child;

  @override
  State<HomeRefreshIndicator> createState() => _HomeRefreshIndicatorState();
}

class _HomeRefreshIndicatorState extends State<HomeRefreshIndicator> {
  Widget? _previous;

  Future<void> _refresh() async {
    // 请求首页时会先清空列表。仅在下拉期间保留当前分类的滚动视图，
    // 避免空列表的加载提示和下拉圆环同时出现。
    _previous = widget.child;
    try {
      await widget.onRefresh();
    } finally {
      if (mounted) setState(() => _previous = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return RefreshIndicator(
      color: palette.eink ? palette.ink : HomePalette.accentOf(context),
      backgroundColor: palette.surface,
      notificationPredicate: (event) => !widget.loading && event.depth == 0,
      onRefresh: _refresh,
      child: widget.loading ? _previous ?? widget.child : widget.child,
    );
  }
}
