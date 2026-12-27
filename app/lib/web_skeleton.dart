// Native skeleton placeholders matching each web tab's layout while the WebView loads or recovers.
import 'package:flutter/material.dart';

/// Native Flutter skeleton shown over a WebView before its first frame is ready or during a
/// `webContentProcessTerminated` reload. Matches web/src/style.css light & dark surfaces so the
/// handoff to the rendered web page has no white flash.
class WebTabSkeleton extends StatefulWidget {
  final int tab; // 0: Timeline, 1: Live, 2: People, other: generic card list
  final bool active;

  const WebTabSkeleton({super.key, required this.tab, required this.active});

  @override
  State<WebTabSkeleton> createState() => _WebTabSkeletonState();
}

class _WebTabSkeletonState extends State<WebTabSkeleton> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
    lowerBound: 0.55,
    upperBound: 1.0,
    value: 1.0,
  );

  bool get _shouldAnimate => widget.active && !MediaQuery.disableAnimationsOf(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(WebTabSkeleton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _syncAnimation();
  }

  void _syncAnimation() {
    if (_shouldAnimate) {
      if (!_pulse.isAnimating) _pulse.repeat(reverse: true);
    } else {
      if (_pulse.isAnimating) _pulse.stop();
      _pulse.value = 1.0;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final bg = dark ? const Color(0xff15171e) : const Color(0xfff4f5f7);
    final surface = dark ? const Color(0xff1e2129) : const Color(0xffffffff);
    final bone = dark ? const Color(0xff2c303b) : const Color(0xffe4e7ee);
    final line = dark ? const Color(0xff262a34) : const Color(0xffdfe2ea);

    return ColoredBox(
      color: bg,
      child: ExcludeSemantics(
        child: FadeTransition(
          opacity: _pulse,
          child: SingleChildScrollView(
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
            child: switch (widget.tab) {
              0 => _TimelineSkeleton(surface: surface, bone: bone, line: line),
              1 => _LiveSkeleton(surface: surface, bone: bone),
              2 => _PeopleSkeleton(surface: surface, bone: bone, line: line),
              _ => _GenericSkeleton(surface: surface, bone: bone),
            },
          ),
        ),
      ),
    );
  }
}

Widget _bar(Color color, {double? width, double height = 14, double radius = 6}) => Container(
      width: width,
      height: height,
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(radius)),
    );

class _TimelineSkeleton extends StatelessWidget {
  final Color surface;
  final Color bone;
  final Color line;

  const _TimelineSkeleton({required this.surface, required this.bone, required this.line});

  @override
  Widget build(BuildContext context) {
    const titleFractions = [0.68, 0.52, 0.74, 0.60];
    const gistFractions = [0.92, 0.84, 0.88, 0.76];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Day picker + calendar link strip
        Row(children: [
          _bar(bone, width: 32, height: 32, radius: 8),
          const SizedBox(width: 8),
          _bar(bone, width: 112, height: 32, radius: 8),
          const SizedBox(width: 8),
          _bar(bone, width: 32, height: 32, radius: 8),
          const Spacer(),
          _bar(bone, width: 44, height: 20, radius: 6),
        ]),
        const SizedBox(height: 10),
        // Search box + ask button stub
        Row(children: [
          Expanded(
            child: Container(
              height: 36,
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: line),
              ),
            ),
          ),
          const SizedBox(width: 6),
          _bar(bone, width: 64, height: 36, radius: 8),
        ]),
        const SizedBox(height: 10),
        // Tag chips strip
        Row(children: [
          _bar(surface, width: 62, height: 28, radius: 14),
          const SizedBox(width: 6),
          _bar(surface, width: 76, height: 28, radius: 14),
          const SizedBox(width: 6),
          _bar(surface, width: 58, height: 28, radius: 14),
          const SizedBox(width: 6),
          _bar(surface, width: 68, height: 28, radius: 14),
        ]),
        const SizedBox(height: 16),
        // Day heading
        _bar(bone, width: 140, height: 18),
        const SizedBox(height: 14),
        // Timeline rail + conversation cards
        for (var i = 0; i < titleFractions.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 22,
                    child: Stack(
                      children: [
                        Positioned(left: 5, top: 0, bottom: 0, child: Container(width: 2, color: line)),
                        Positioned(
                          left: 0,
                          top: 18,
                          child: Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(color: bone, shape: BoxShape.circle),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(color: surface, borderRadius: BorderRadius.circular(12)),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          FractionallySizedBox(widthFactor: 0.42, child: _bar(bone, height: 11)),
                          const SizedBox(height: 10),
                          FractionallySizedBox(widthFactor: titleFractions[i], child: _bar(bone, height: 16)),
                          const SizedBox(height: 10),
                          FractionallySizedBox(widthFactor: gistFractions[i], child: _bar(bone, height: 12)),
                          const SizedBox(height: 6),
                          FractionallySizedBox(widthFactor: 0.56, child: _bar(bone, height: 12)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _LiveSkeleton extends StatelessWidget {
  final Color surface;
  final Color bone;

  const _LiveSkeleton({required this.surface, required this.bone});

  @override
  Widget build(BuildContext context) {
    const widths = [0.88, 0.72, 0.94, 0.65, 0.82];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Compact day picker + recording status strip
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: surface, borderRadius: BorderRadius.circular(12)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                _bar(bone, width: 120, height: 28, radius: 8),
                const Spacer(),
                _bar(bone, width: 70, height: 20, radius: 8),
              ]),
              const SizedBox(height: 10),
              _bar(bone, width: 180, height: 12),
            ],
          ),
        ),
        const SizedBox(height: 14),
        // Caption stream placeholders
        for (final w in widths)
          Padding(
            padding: const EdgeInsets.only(bottom: 14),
            child: LayoutBuilder(
              builder: (_, c) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    _bar(bone, width: 52, height: 11),
                    const SizedBox(width: 8),
                    _bar(bone, width: 64, height: 11),
                  ]),
                  const SizedBox(height: 8),
                  _bar(bone, width: c.maxWidth * w, height: 15),
                  const SizedBox(height: 6),
                  _bar(bone, width: c.maxWidth * (w * 0.68), height: 15),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _PeopleSkeleton extends StatelessWidget {
  final Color surface;
  final Color bone;
  final Color line;

  const _PeopleSkeleton({required this.surface, required this.bone, required this.line});

  @override
  Widget build(BuildContext context) {
    const nameWidths = [96.0, 78.0, 112.0, 88.0, 104.0, 82.0];
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: surface, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            _bar(bone, width: 72, height: 20),
            const Spacer(),
            _bar(bone, width: 88, height: 28, radius: 8),
          ]),
          const SizedBox(height: 12),
          Container(
            height: 40,
            decoration: BoxDecoration(color: line.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(10)),
          ),
          const SizedBox(height: 10),
          for (var i = 0; i < nameWidths.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(color: bone, shape: BoxShape.circle),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        _bar(bone, width: nameWidths[i], height: 15),
                        const Spacer(),
                        _bar(bone, width: 46, height: 11),
                      ]),
                      const SizedBox(height: 8),
                      _bar(bone, width: 170 - (i % 3) * 24, height: 12),
                    ],
                  ),
                ),
              ]),
            ),
        ],
      ),
    );
  }
}

class _GenericSkeleton extends StatelessWidget {
  final Color surface;
  final Color bone;

  const _GenericSkeleton({required this.surface, required this.bone});

  @override
  Widget build(BuildContext context) => Column(
        children: [
          for (var i = 0; i < 3; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(color: surface, borderRadius: BorderRadius.circular(12)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _bar(bone, width: 120, height: 14),
                    const SizedBox(height: 10),
                    _bar(bone, height: 12),
                    const SizedBox(height: 6),
                    _bar(bone, width: 180, height: 12),
                  ],
                ),
              ),
            ),
        ],
      );
}
