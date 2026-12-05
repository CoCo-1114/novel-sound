import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import 'home/home_design.dart';

class CommentActivity extends StatelessWidget {
  const CommentActivity({
    super.key,
    required this.time,
    required this.diggCount,
    required this.color,
    this.readOnlyReplyCount = 0,
  });

  final String time;
  final int diggCount;
  final Color color;
  final int readOnlyReplyCount;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(color: color, fontSize: 12.5, height: 1.3);
    return Row(
      children: [
        Expanded(
          child: Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              if (time.isNotEmpty) Text(time, style: style),
              Text(
                readOnlyReplyCount > 0 ? '回复 $readOnlyReplyCount' : '回复',
                style: style,
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Semantics(
          label: '$diggCount人点赞',
          excludeSemantics: true,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(LucideIcons.heart, size: 18, color: color),
              const SizedBox(width: 5),
              Text('$diggCount', style: style),
            ],
          ),
        ),
      ],
    );
  }
}

class CommentReplyToggle extends StatelessWidget {
  const CommentReplyToggle({
    super.key,
    required this.count,
    required this.expanded,
    required this.loading,
    required this.color,
    required this.onTap,
  });

  final int count;
  final bool expanded;
  final bool loading;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final label = loading
        ? '加载中'
        : expanded
        ? '收起'
        : '展开 $count 条回复';
    return HomePressable(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 24,
              child: Divider(
                height: 1,
                thickness: 1,
                color: color.withValues(alpha: 0.45),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(label, style: TextStyle(color: color)),
            ),
            if (!loading) ...[
              const SizedBox(width: 4),
              Icon(
                expanded ? LucideIcons.chevron_up : LucideIcons.chevron_down,
                size: 14,
                color: color,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class CommentReplyAuthor extends StatelessWidget {
  const CommentReplyAuthor({
    super.key,
    required this.userName,
    required this.replyToUserName,
    required this.style,
  });

  final String userName;
  final String replyToUserName;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final author = userName.isEmpty ? '读者' : userName;
    if (replyToUserName.isEmpty) return Text(author, style: style);
    return Text(
      '$author  ▸  $replyToUserName',
      semanticsLabel: '$author 回复 $replyToUserName',
      style: style,
    );
  }
}
