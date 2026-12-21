// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cupertino_ui/src/liquid_glass/widgets/effects/progressive_blur.dart'
    show ProgressiveBlur, ProgressiveBlurDirection;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Rows of coloured dashes with hairlines between them, and red hairlines
/// down the page: fine detail in both axes, like text on a list.
class _Page extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final random = math.Random(7);
    final black = Paint()..color = const Color(0xFF000000);
    final red = Paint()..color = const Color(0xFFFF0000);
    for (double y = 0; y < size.height; y += 22) {
      final colour = Paint()
        ..color = Color.fromARGB(
          255,
          random.nextInt(200),
          random.nextInt(200),
          random.nextInt(200),
        );
      double x = 8;
      while (x < size.width - 8) {
        final double length = 4.0 + random.nextInt(30);
        canvas.drawRect(Rect.fromLTWH(x, y + 4, length, 1.0 + random.nextInt(3)), colour);
        canvas.drawRect(Rect.fromLTWH(x, y + 10, length * 0.6, 2 / 3), black);
        x += length + 5;
      }
      canvas.drawRect(Rect.fromLTWH(0, y + 18, size.width, 1 / 3), black);
    }
    for (double x = 0; x < size.width; x += 50) {
      canvas.drawRect(Rect.fromLTWH(x, 0, 1 / 3, size.height), red);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

const double _strip = 120;

/// Where the blur is strong it is computed at half resolution, and only the
/// sharp end of the strip at full resolution. The result has to match the
/// blur computed at full resolution throughout, and nothing outside the strip
/// may change.
///
/// Needs shader image filters (`flutter test --enable-impeller`).
void main() {
  final bool shaderFilters = ui.ImageFilter.isShaderFilterSupported;

  // The reference reads every texel. By default a strip at full resolution
  // skips every other one where the blur is strong, which is further from
  // the gaussian than the half-resolution blur is.
  setUp(() => ProgressiveBlur.debugEveryTexel = true);
  tearDown(() {
    ProgressiveBlur.debugHalfResolution = true;
    ProgressiveBlur.debugEveryTexel = false;
  });

  Widget scene(
    GlobalKey root,
    ProgressiveBlurDirection direction, {
    double scroll = 0,
    Offset inset = Offset.zero,
    bool ownPass = false,
    double opacity = 1,
    double scale = 1,
    double strip = _strip,
  }) {
    final bool vertical =
        direction == ProgressiveBlurDirection.topToBottom ||
        direction == ProgressiveBlurDirection.bottomToTop;
    Widget content = Stack(
      children: <Widget>[
        Positioned(
          left: 0,
          right: 0,
          top: -scroll,
          height: 2000,
          child: CustomPaint(painter: _Page()),
        ),
        Align(
          alignment: switch (direction) {
            ProgressiveBlurDirection.topToBottom => Alignment.topCenter,
            ProgressiveBlurDirection.bottomToTop => Alignment.bottomCenter,
            ProgressiveBlurDirection.leftToRight => Alignment.centerLeft,
            ProgressiveBlurDirection.rightToLeft => Alignment.centerRight,
          },
          child: SizedBox(
            width: vertical ? double.infinity : strip,
            height: vertical ? strip : double.infinity,
            child: ProgressiveBlur(direction: direction),
          ),
        ),
      ],
    );
    if (scale != 1) {
      content = Transform.scale(scale: scale, child: content);
    }
    if (ownPass) {
      content = BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 0.01, sigmaY: 0.01),
        child: content,
      );
    }
    if (opacity != 1) {
      content = Opacity(opacity: opacity, child: content);
    }
    return Directionality(
      textDirection: TextDirection.ltr,
      child: RepaintBoundary(
        key: root,
        child: ColoredBox(
          color: const Color(0xFFFFFFFF),
          child: Padding(
            padding: EdgeInsets.only(left: inset.dx, top: inset.dy),
            child: ClipRect(child: content),
          ),
        ),
      ),
    );
  }

  Future<Uint8List> capture(
    WidgetTester tester,
    Widget Function(GlobalKey root) build, {
    required bool halfResolution,
  }) async {
    ProgressiveBlur.debugHalfResolution = halfResolution;
    final GlobalKey root = GlobalKey();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(build(root));
    await tester.pumpAndSettle();
    final boundary = root.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final ui.Image image = (await tester.runAsync(
      () => boundary.toImage(pixelRatio: tester.view.devicePixelRatio),
    ))!;
    final ByteData bytes = (await tester.runAsync<ByteData?>(() => image.toByteData()))!;
    image.dispose();
    return bytes.buffer.asUint8List();
  }

  /// Peak signal-to-noise ratio of [b] against [a] inside [strip], and the
  /// largest difference of any channel outside it.
  (double, int) compare(Uint8List a, Uint8List b, Size size, Rect strip) {
    final int width = size.width.round();
    final int height = size.height.round();
    var squares = 0.0;
    var count = 0;
    var outside = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final bool inside = strip.contains(Offset(x + 0.5, y + 0.5));
        for (var c = 0; c < 3; c++) {
          final int i = (y * width + x) * 4 + c;
          final int d = a[i] - b[i];
          if (inside) {
            squares += d * d;
            count++;
          } else {
            outside = math.max(outside, d.abs());
          }
        }
      }
    }
    final double psnr = squares == 0
        ? double.infinity
        : 10 * math.log(255 * 255 / (squares / count)) / math.ln10;
    return (psnr, outside);
  }

  Rect stripRect(
    ProgressiveBlurDirection direction,
    Size size,
    double dpr, {
    Offset inset = Offset.zero,
  }) {
    final double s = _strip * dpr;
    final double left = inset.dx * dpr;
    final double top = inset.dy * dpr;
    return switch (direction) {
      ProgressiveBlurDirection.topToBottom => Rect.fromLTRB(left, top, size.width, top + s),
      ProgressiveBlurDirection.bottomToTop => Rect.fromLTRB(
        left,
        size.height - s,
        size.width,
        size.height,
      ),
      ProgressiveBlurDirection.leftToRight => Rect.fromLTRB(left, top, left + s, size.height),
      ProgressiveBlurDirection.rightToLeft => Rect.fromLTRB(
        size.width - s,
        top,
        size.width,
        size.height,
      ),
    };
  }

  int blurLayers(WidgetTester tester) => tester.layers.whereType<BackdropFilterLayer>().length;

  // Odd sizes on purpose: the half-resolution copy then ends on half a texel.
  const views = <(double, Size)>[
    (1.0, Size(301, 401)),
    (2.0, Size(783, 1201)),
    (3.0, Size(1176, 1803)),
    (3.0, Size(1173, 1800)),
  ];

  for (final (double dpr, Size size) in views) {
    for (final ProgressiveBlurDirection direction in ProgressiveBlurDirection.values) {
      testWidgets(
        'matches the full-resolution blur, ${direction.name}, '
        '${size.width.round()}x${size.height.round()} at ${dpr.round()}x',
        // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
        // See https://github.com/flutter/flutter/issues/197718.
        skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
        (tester) async {
          tester.view.devicePixelRatio = dpr;
          tester.view.physicalSize = size;
          addTearDown(tester.view.reset);
          await tester.runAsync(ProgressiveBlur.preload);

          Widget build(GlobalKey root) => scene(root, direction);
          final Uint8List full = await capture(tester, build, halfResolution: false);
          final Uint8List half = await capture(tester, build, halfResolution: true);
          expect(blurLayers(tester), 2);
          final (double psnr, int outside) = compare(
            full,
            half,
            size,
            stripRect(direction, size, dpr),
          );
          // At 1x the row or column that an odd size leaves over weighs more.
          expect(psnr, greaterThan(dpr < 2 ? 46 : 48));
          expect(outside, 0);
        },
      );
    }
  }

  testWidgets(
    'matches at every scroll position and under an offset clip',
    // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
    // See https://github.com/flutter/flutter/issues/197718.
    skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
    (tester) async {
      const dpr = 3.0;
      const size = Size(1176, 1803);
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.runAsync(ProgressiveBlur.preload);

      const ProgressiveBlurDirection direction = ProgressiveBlurDirection.topToBottom;
      for (final (double scroll, Offset inset) in const <(double, Offset)>[
        (1 / 3, Offset.zero),
        (2 / 3, Offset.zero),
        (7.0, Offset.zero),
        (0.0, Offset(11 / 3, 61 / 3)),
        (0.0, Offset(16, 60)),
      ]) {
        Widget build(GlobalKey root) => scene(root, direction, scroll: scroll, inset: inset);
        final Uint8List full = await capture(tester, build, halfResolution: false);
        final Uint8List half = await capture(tester, build, halfResolution: true);
        final (double psnr, int outside) = compare(
          full,
          half,
          size,
          stripRect(direction, size, dpr, inset: inset),
        );
        expect(psnr, greaterThan(48), reason: 'scroll $scroll, inset $inset');
        expect(outside, 0, reason: 'scroll $scroll, inset $inset');
      }
    },
  );

  testWidgets(
    'draws two parts that share one backdrop',
    // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
    // See https://github.com/flutter/flutter/issues/197718.
    skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
    (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(1176, 1803);
      addTearDown(tester.view.reset);
      await tester.runAsync(ProgressiveBlur.preload);

      await tester.pumpWidget(scene(GlobalKey(), ProgressiveBlurDirection.topToBottom));
      await tester.pumpAndSettle();
      final List<BackdropFilterLayer> layers = tester.layers
          .whereType<BackdropFilterLayer>()
          .toList();
      expect(layers, hasLength(2));
      expect(layers.map((layer) => layer.backdropKey).toSet(), hasLength(1));
      expect(layers.first.backdropKey, isNotNull);
    },
  );

  // The half-resolution texels are laid out along the pixels of the root pass.
  // In a pass of its own, or under an ancestor that scales the strip (a route
  // pushed back behind a sheet, a hero zoom), the strip no longer knows where
  // they are, so it is blurred at full resolution.
  for (final (String name, Widget Function(GlobalKey root) build)
      in <(String, Widget Function(GlobalKey))>[
        (
          'inside another backdrop pass',
          (root) => scene(root, ProgressiveBlurDirection.topToBottom, ownPass: true),
        ),
        (
          'under a translucent ancestor',
          (root) => scene(root, ProgressiveBlurDirection.topToBottom, opacity: 0.5),
        ),
        (
          'under a scaled ancestor',
          (root) => scene(root, ProgressiveBlurDirection.topToBottom, scale: 0.9),
        ),
      ]) {
    testWidgets(
      'keeps the full resolution $name',
      // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
      // See https://github.com/flutter/flutter/issues/197718.
      skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
      (tester) async {
        const dpr = 3.0;
        const size = Size(1176, 1803);
        tester.view.devicePixelRatio = dpr;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        await tester.runAsync(ProgressiveBlur.preload);

        final Uint8List full = await capture(tester, build, halfResolution: false);
        final int layersAtFull = blurLayers(tester);
        final Uint8List half = await capture(tester, build, halfResolution: true);
        expect(blurLayers(tester), layersAtFull);
        final (double psnr, int outside) = compare(
          full,
          half,
          size,
          stripRect(ProgressiveBlurDirection.topToBottom, size, dpr),
        );
        expect(psnr, double.infinity);
        expect(outside, 0);
      },
    );
  }

  // An ancestor that starts to fade only pushes a new layer; the strip is not
  // painted again. It has to notice while the frame is composited, use the
  // full resolution for that frame, and settle in the next.
  testWidgets(
    'falls back for a frame when an ancestor starts to fade',
    // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
    // See https://github.com/flutter/flutter/issues/197718.
    skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
    (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(1176, 1803);
      addTearDown(tester.view.reset);
      await tester.runAsync(ProgressiveBlur.preload);

      Widget build(double opacity) => Directionality(
        textDirection: TextDirection.ltr,
        child: Opacity(
          opacity: opacity,
          child: const RepaintBoundary(
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(height: _strip, child: ProgressiveBlur()),
            ),
          ),
        ),
      );
      await tester.pumpWidget(build(1));
      await tester.pumpAndSettle();
      expect(blurLayers(tester), 2);
      final ui.ImageFilter? split = tester.layers.whereType<BackdropFilterLayer>().first.filter;

      await tester.pumpWidget(build(0.5));
      // This frame: the layers of the split strip, both with the full
      // resolution blur.
      final List<BackdropFilterLayer> fallback = tester.layers
          .whereType<BackdropFilterLayer>()
          .toList();
      expect(fallback, hasLength(2));
      expect(fallback.first.filter, isNot(equals(split)));
      expect(fallback.last.filter, same(fallback.first.filter));

      await tester.pumpAndSettle();
      expect(blurLayers(tester), 1);

      await tester.pumpWidget(build(1));
      await tester.pumpAndSettle();
      expect(blurLayers(tester), 2);
    },
  );

  // The cut between the two parts lands on an even pixel. In a strip of a
  // pixel or two that leaves one part empty, and no layer is pushed for it.
  testWidgets(
    'draws a strip too short to split as one layer',
    // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
    // See https://github.com/flutter/flutter/issues/197718.
    skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
    (tester) async {
      const dpr = 3.0;
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = const Size(1176, 1803);
      addTearDown(tester.view.reset);
      await tester.runAsync(ProgressiveBlur.preload);

      for (final strip in <double>[1 / 3, 2 / 3, 1.0, 4 / 3]) {
        for (final ProgressiveBlurDirection direction in ProgressiveBlurDirection.values) {
          await capture(
            tester,
            (root) => scene(root, direction, strip: strip),
            halfResolution: true,
          );
          expect(blurLayers(tester), 1, reason: '$direction, strip of $strip');
        }
      }
    },
  );
}
