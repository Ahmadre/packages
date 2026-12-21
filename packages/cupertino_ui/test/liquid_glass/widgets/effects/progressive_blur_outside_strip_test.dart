// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cupertino_ui/src/liquid_glass/widgets/effects/progressive_blur.dart'
    show ProgressiveBlur, ProgressiveBlurDirection, progressiveBlurUniforms;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const double _size = 300;
const double _maxSigma = 20;

/// A checkerboard of two-pixel fields, which any blur turns grey.
class _Checkerboard extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final black = Paint()..color = const Color(0xFF000000);
    for (var y = 0; y * 2 < size.height; y++) {
      for (int x = y % 2; x * 2 < size.width; x += 2) {
        canvas.drawRect(Rect.fromLTWH(x * 2.0, y * 2.0, 2, 2), black);
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

Future<ByteData> _capture(WidgetTester tester, Widget child) async {
  final GlobalKey<State<StatefulWidget>> root = GlobalKey();
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(RepaintBoundary(key: root, child: child));
  await tester.pumpAndSettle();
  final boundary = root.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final ui.Image image = (await tester.runAsync(
    () => boundary.toImage(pixelRatio: tester.view.devicePixelRatio),
  ))!;
  addTearDown(image.dispose);
  return (await tester.runAsync<ByteData?>(() => image.toByteData()))!;
}

/// The engine runs every blur pass over the whole backdrop, whatever the size
/// of the strip. A strip in the middle of the screen (a bar above the
/// keyboard) has plenty of backdrop past its strong edge, where nothing of the
/// blur is ever shown. The passes leave it as it is, apart from what the strip
/// itself reads.
///
/// Needs shader image filters (`flutter test --enable-impeller`).
void main() {
  final bool shaderFilters = ui.ImageFilter.isShaderFilterSupported;

  tearDown(() => ProgressiveBlur.debugSkipOutside = true);

  for (final ProgressiveBlurDirection direction in ProgressiveBlurDirection.values) {
    for (final axis in <int>[0, 1, 2]) {
      testWidgets(
        'a pass blurs nothing far outside the strip, ${direction.name}, axis $axis',
        // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
        // See https://github.com/flutter/flutter/issues/197718.
        skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(_size, _size);
          addTearDown(tester.view.reset);

          const strip = Rect.fromLTRB(100, 100, 200, 200);
          final ui.FragmentProgram program = (await tester.runAsync(
            () => ui.FragmentProgram.fromAsset(
              'packages/cupertino_ui/src/liquid_glass/shaders/progressive_blur.frag',
            ),
          ))!;
          final ui.FragmentShader shader = program.fragmentShader();
          addTearDown(shader.dispose);
          final List<double> uniforms = progressiveBlurUniforms(
            origin: strip.topLeft,
            size: strip.size,
            devicePixelRatio: 1,
            maxSigma: _maxSigma,
            falloff: 1.2,
            direction: direction,
            axis: axis.toDouble(),
          );
          for (var i = 0; i < uniforms.length; i++) {
            shader.setFloat(2 + i, uniforms[i]);
          }
          const unbounded = 32768.0;
          for (final (int i, double value) in const <(int, double)>[
            (10, unbounded),
            (11, unbounded),
            (12, 0),
            (13, 1),
            (14, unbounded),
            (15, unbounded),
            (16, 1),
            (17, 1),
          ]) {
            shader.setFloat(i, value);
          }

          final Widget page = SizedBox.square(
            dimension: _size,
            child: ColoredBox(
              color: const Color(0xFFFFFFFF),
              child: CustomPaint(painter: _Checkerboard()),
            ),
          );
          final ByteData before = await _capture(tester, page);
          final ByteData after = await _capture(
            tester,
            ImageFiltered(imageFilter: ui.ImageFilter.shader(shader), child: page),
          );

          // The horizontal pass still blurs the rows above and below the strip
          // that the vertical pass reads. The vertical pass expects the border
          // the engine puts around the result of the horizontal one, and there
          // is none here, so it reads one pixel off at the very edge.
          final double readAcross = axis == 0 ? 3 * _maxSigma + 4 : 0;
          final outside = Rect.fromLTRB(
            strip.left - 8,
            strip.top - 8 - readAcross,
            strip.right + 8,
            strip.bottom + 8 + readAcross,
          );
          var changed = 0;
          var blurred = 0;
          for (var y = 2; y < _size - 2; y++) {
            for (var x = 2; x < _size - 2; x++) {
              final int i = (y * _size.round() + x) * 4;
              final int d = (before.getUint8(i) - after.getUint8(i)).abs();
              final at = Offset(x + 0.5, y + 0.5);
              if (strip.contains(at)) {
                if (d > 64) {
                  blurred++;
                }
              } else if (!outside.contains(at) && d > 2) {
                changed++;
              }
            }
          }
          expect(changed, 0, reason: 'pixels changed far outside the strip');
          expect(blurred, greaterThan(1000), reason: 'the strip is blurred');
        },
      );
    }
  }

  // The strip reads the backdrop next to it, so leaving the rest alone must not
  // change a single pixel of the result.
  for (final (double dpr, double maxSigma) in <(double, double)>[(1, 4), (3, 20)]) {
    for (final ProgressiveBlurDirection direction in ProgressiveBlurDirection.values) {
      testWidgets(
        'draws the same strip, ${direction.name}, sigma $maxSigma at ${dpr.round()}x',
        // TODO(pjkammer): Ensure this runs in CI once --enable-impeller is enabled.
        // See https://github.com/flutter/flutter/issues/197718.
        skip: !shaderFilters, // [intended] Needs shader image filters: run with --enable-impeller.
        (tester) async {
          tester.view.devicePixelRatio = dpr;
          tester.view.physicalSize = const Size(_size, _size) * dpr;
          addTearDown(tester.view.reset);
          await tester.runAsync(ProgressiveBlur.preload);

          final Widget page = Directionality(
            textDirection: TextDirection.ltr,
            child: Stack(
              children: <Widget>[
                const Positioned.fill(child: ColoredBox(color: Color(0xFFFFFFFF))),
                Positioned.fill(child: CustomPaint(painter: _Checkerboard())),
                Positioned.fromRect(
                  rect: const Rect.fromLTRB(40, 110, 260, 190),
                  child: ProgressiveBlur(direction: direction, maxSigma: maxSigma),
                ),
              ],
            ),
          );
          ProgressiveBlur.debugSkipOutside = false;
          final Uint8List everywhere = (await _capture(tester, page)).buffer.asUint8List();
          ProgressiveBlur.debugSkipOutside = true;
          final Uint8List skipped = (await _capture(tester, page)).buffer.asUint8List();
          expect(skipped, everywhere);
        },
      );
    }
  }
}
