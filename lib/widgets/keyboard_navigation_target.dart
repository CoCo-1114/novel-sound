import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Adds keyboard activation and a visible focus outline without taking gestures.
class KeyboardNavigationTarget extends StatefulWidget {
  const KeyboardNavigationTarget({
    super.key,
    required this.onActivate,
    required this.focusColor,
    required this.child,
  });

  final VoidCallback onActivate;
  final Color focusColor;
  final Widget child;

  @override
  State<KeyboardNavigationTarget> createState() =>
      _KeyboardNavigationTargetState();
}

class _KeyboardNavigationTargetState extends State<KeyboardNavigationTarget> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    includeFocusSemantics: false,
    onShowFocusHighlight: (value) => setState(() => _focused = value),
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
    },
    actions: {
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          widget.onActivate();
          return null;
        },
      ),
    },
    child: DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: _focused ? widget.focusColor : Colors.transparent,
          width: 2,
        ),
      ),
      child: widget.child,
    ),
  );
}
