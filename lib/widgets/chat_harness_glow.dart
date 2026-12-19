/// Chat harness glow — the warm amber halo, and what it means.
///
/// Three states, all amber on dark, restrained enough for tactical
/// use (the glow is a status light, not decoration):
///  - [ChatGlowState.idle]: steady soft halo. The harness is
///    waiting. Border amber at ~45%, one soft outer shadow.
///  - [ChatGlowState.listening]: brighter halo that breathes
///    (1.6 s cycle). The mic is live and the harness is listening.
///  - [ChatGlowState.working]: tighter mid-strength halo with a
///    slow pulse (2.4 s cycle). The harness is thinking or
///    executing a change.
///
/// The glow wraps the INSIDE and the OUTSIDE: the outer shadow
/// spills past the border, and a faint top gradient lights the
/// inside edge, so the control reads as lit glass rather than a
/// flat button. Only the page's header/mic and the launcher button
/// glow — message bubbles never do.
library;

import 'package:flutter/material.dart';

import '../theme.dart';

enum ChatGlowState { idle, listening, working }

/// A container with the harness glow for [state]. When [animate]
/// is true the listening/working states breathe; the launcher
/// button uses the static idle glow (it is not live while the page
/// is closed).
class ChatGlowContainer extends StatefulWidget {
  const ChatGlowContainer({
    super.key,
    required this.state,
    required this.child,
    this.animate = true,
    this.borderRadius = 16,
    this.padding,
    this.fill = OutrideColors.surface,
  });

  final ChatGlowState state;
  final Widget child;
  final bool animate;
  final double borderRadius;
  final EdgeInsets? padding;

  /// Fill under the inner top-light gradient. Default the dark
  /// panel surface; the launcher button passes the amber accent.
  final Color fill;

  @override
  State<ChatGlowContainer> createState() => _ChatGlowContainerState();
}

class _ChatGlowContainerState extends State<ChatGlowContainer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  );

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  /// The ticker runs ONLY while the glow actually breathes
  /// (listening/working with animation on). The static idle glow
  /// — including the docked button on the Picture tab — never
  /// rebuilds every frame.
  void _syncTicker() {
    final animated = widget.animate && widget.state != ChatGlowState.idle;
    if (animated) {
      if (!_pulse.isAnimating) _pulse.repeat(reverse: true);
    } else {
      _pulse.stop();
    }
  }

  @override
  void didUpdateWidget(ChatGlowContainer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = switch (widget.state) {
      ChatGlowState.idle => const Duration(milliseconds: 1600),
      ChatGlowState.listening => const Duration(milliseconds: 1600),
      ChatGlowState.working => const Duration(milliseconds: 2400),
    };
    if (_pulse.duration != target) _pulse.duration = target;
    _syncTicker();
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final animated = widget.animate && widget.state != ChatGlowState.idle;
    final body = AnimatedBuilder(
      animation: _pulse,
      builder: (context, child) {
        // Breathing factor 0..1; idle is steady at the low end.
        final breathe = animated ? _pulse.value : 0.0;
        final (border, shadowColor, blur, spread) = switch (widget.state) {
          ChatGlowState.idle => (
              OutrideColors.accent.withAlpha(115),
              OutrideColors.accent.withAlpha(60),
              24.0,
              1.0,
            ),
          ChatGlowState.listening => (
              OutrideColors.accent.withAlpha(200 + (55 * breathe).round()),
              OutrideColors.accent.withAlpha(120 + (60 * breathe).round()),
              30.0 + 8.0 * breathe,
              2.0 + 1.5 * breathe,
            ),
          ChatGlowState.working => (
              OutrideColors.accent.withAlpha(150 + (40 * breathe).round()),
              OutrideColors.accent.withAlpha(80 + (40 * breathe).round()),
              20.0 + 4.0 * breathe,
              1.0,
            ),
        };
        return Container(
          padding: widget.padding,
          decoration: BoxDecoration(
            border: Border.all(color: border, width: 1.5),
            borderRadius: BorderRadius.circular(widget.borderRadius),
            boxShadow: [
              BoxShadow(
                color: shadowColor,
                blurRadius: blur,
                spreadRadius: spread,
              ),
            ],
            // Inner glow: faint warm light along the top edge,
            // over the fill.
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color.alphaBlend(
                  const Color(0x14F3BF3E),
                  widget.fill,
                ),
                widget.fill,
              ],
              stops: const [0.0, 0.35],
            ),
          ),
          child: child,
        );
      },
      child: widget.child,
    );
    return body;
  }
}
