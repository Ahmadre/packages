// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// The edge a [ProgressiveBlur] is *strongest* at; it eases to perfectly sharp
/// at the opposite edge. Named after the direction the blur travels — e.g.
/// [topToBottom] is heavy at the top and dissolves downward (the classic
/// app-bar / status-bar look), [bottomToTop] is heavy at the bottom (e.g. a
/// bottom bar or a fade above a docked toolbar).
enum ProgressiveBlurDirection {
  /// Strong at the top edge, sharp at the bottom.
  topToBottom,

  /// Strong at the bottom edge, sharp at the top.
  bottomToTop,

  /// Strong at the left edge, sharp at the right.
  leftToRight,

  /// Strong at the right edge, sharp at the left.
  rightToLeft;

  /// The `uDirection` uniform value the shader expects (0 top, 1 bottom, 2 left,
  /// 3 right = where the blur is strongest).
  double get _uniform => index.toDouble();
}

/// A *progressive* (graduated) backdrop blur — the Signal / iOS-26 header look:
/// a clean gaussian frost that is strongest at one edge and eases to perfectly
/// sharp at the opposite edge. Stack it behind a translucent app bar so content
/// dissolves beneath it instead of ending on a hard cut-off.
///
/// Unlike [BackdropFilter] with [ui.ImageFilter.blur], which applies the same
/// blur everywhere, the blur here fades out across the widget. It needs no
/// special ancestor, so it can back any bar.
///
/// ## How it works: a separable two-pass blur that samples the backdrop
///
/// The naive "blur then fade with a ShaderMask" recipe does NOT work: a
/// [BackdropFilter]'s captured backdrop is not included in an ancestor
/// [ShaderMask]'s layer on Impeller, so the mask reveals nothing and iOS shows
/// no blur at all. Instead this uses [ui.ImageFilter.shader]: a fragment shader
/// runs as the [ui.ImageFilter] of a [BackdropFilter], so the engine binds the
/// captured backdrop to the shader's sampler — sampling it reliably on every
/// backend that supports shader image filters. The `progressive_blur.frag`
/// shader blurs that backdrop with a gaussian whose sigma follows the gradient,
/// normalized over the widget's own device-pixel rectangle because the bound
/// texture is the whole backdrop. It runs twice, horizontally then vertically,
/// composed into one image filter.
///
/// Where the blur is strong, nothing finer than a few pixels survives it, so
/// that part of the strip is blurred on a half-resolution copy of the backdrop.
/// The sharp end, where text is still readable, stays at full resolution and
/// is blurred over both axes in a single pass. Both parts replace what is
/// under them and meet on a pixel border. A strip whose position in the
/// backdrop is not known exactly (inside an [Opacity], a [ShaderMask], another
/// backdrop filter or a clip with [Clip.antiAliasWithSaveLayer], or under a
/// scale, rotation or skew) is blurred at full resolution in two passes.
///
/// Drive [maxSigma] from a scroll offset to fade the blur in/out (0 → sharp).
///
/// ```dart
/// Stack(
///   children: [
///     const Positioned(top: 0, left: 0, right: 0, height: 96,
///       child: ProgressiveBlur(maxSigma: 20)),
///     // ... your translucent app bar on top ...
///   ],
/// )
/// ```
///
/// Call [preload] once from `main()` (after the binding is initialized) to
/// pre-compile the shader so the first bar paint already has it.
///
/// On backends that can't run shader image filters (Skia, the web), and until
/// the shader has loaded, the widget falls back to a uniform backdrop blur.
///
/// Known limitations:
///
///  * The blur region is measured when this widget paints. If an ancestor
///    moves it without repainting it (for example a route transition that
///    translates a repaint boundary), the widget notices when the frame is
///    composited and repaints, so the gradient catches up one frame later
///    (https://github.com/flutter/flutter/issues/197654).
///  * The region uses the widget's untransformed size, so under an ancestor
///    scale transform the gradient is spread over the wrong extent. Scaled
///    down, it can end on a hard edge
///    (https://github.com/flutter/flutter/issues/197661).
class ProgressiveBlur extends StatefulWidget {
  /// Creates a new [ProgressiveBlur].
  const ProgressiveBlur({
    super.key,
    this.maxSigma = 18,
    this.direction = ProgressiveBlurDirection.topToBottom,
    this.falloff = 1.2,
  }) : // Also false for NaN (`isFinite` isn't allowed in a const constructor).
       assert(maxSigma < double.infinity, 'maxSigma must not be NaN or positive infinity.'),
       assert(
         falloff > 0 && falloff < double.infinity,
         'falloff must be a positive, finite number.',
       );

  /// Blur sigma (logical px) at the strong edge. 0 or less (including negative
  /// infinity) ⇒ no blur (passthrough). Must not be NaN or positive infinity.
  /// Defaults to a moderate 18.
  final double maxSigma;

  /// Which edge the blur is strongest at (it eases to sharp at the opposite
  /// edge). Defaults to [ProgressiveBlurDirection.topToBottom].
  final ProgressiveBlurDirection direction;

  /// Shape of the blur gradient.
  ///
  /// At a fraction `t` of the way from the strong edge to the opposite edge,
  /// the blur sigma is `maxSigma * pow(1 - t, falloff)`. A value of 1 fades
  /// linearly, values above 1 fade faster near the strong edge, and values
  /// below 1 keep the blur strong further in.
  ///
  /// Must be positive and finite. Defaults to 1.2.
  final double falloff;

  /// Whether the strong part of a strip may be blurred at half resolution.
  ///
  /// Tests turn this off to compare against the full-resolution blur.
  @visibleForTesting
  static bool debugHalfResolution = true;

  /// Whether a strip at full resolution reads every texel as well, as the
  /// half-resolution part always does.
  ///
  /// Tests turn this on, together with [debugHalfResolution] off, for a
  /// reference that is the exact gaussian.
  @visibleForTesting
  static bool debugEveryTexel = false;

  /// Whether the passes leave the backdrop far outside the strip as it is.
  ///
  /// Tests turn this off to check that doing so changes no pixel.
  @visibleForTesting
  static bool debugSkipOutside = true;

  // ── Shader program: compiled once, process-wide ───────────────────────────
  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram>? _loading;

  /// Pre-compiles the blur shader so the first bar paint already has it. Safe to
  /// call repeatedly (compiled once). Call from `main()` after the binding is
  /// initialized. Never throws — on failure the widget falls back to a uniform
  /// blur.
  static Future<void> preload() async {
    if (_program != null || !ui.ImageFilter.isShaderFilterSupported) {
      return;
    }
    // The pubspec declares the shader as `packages/cupertino_ui/...`, so apps and
    // this package's own tests load it under the same key.
    final Future<ui.FragmentProgram> loading = _loading ??= ui.FragmentProgram.fromAsset(
      'packages/cupertino_ui/src/liquid_glass/shaders/progressive_blur.frag',
    );
    try {
      _program = await loading;
    } catch (e) {
      // Graceful degradation: the widget falls back to a uniform blur. Clear
      // the failed load so a later call can retry, unless a retry has already
      // started.
      if (identical(_loading, loading)) {
        _loading = null;
      }
      debugPrint('progressive_blur.frag load failed, using uniform-blur fallback: $e');
    }
  }

  @override
  State<ProgressiveBlur> createState() => _ProgressiveBlurState();
}

/// The instances of the blur program one strip needs. They all run the same
/// program with different uniforms, see [_RenderProgressiveBlur.paint].
class _BlurShaders {
  _BlurShaders(ui.FragmentProgram program)
    : horizontal = program.fragmentShader(),
      vertical = program.fragmentShader(),
      edge = program.fragmentShader(),
      fallbackHorizontal = program.fragmentShader(),
      fallbackVertical = program.fragmentShader();

  /// The two passes of the strip, or of its strong part at half resolution.
  final ui.FragmentShader horizontal;
  final ui.FragmentShader vertical;

  /// The single pass over both axes for the sharp end of a split strip.
  final ui.FragmentShader edge;

  /// The two passes at full resolution over the whole strip, for a frame in
  /// which the strip turns out not to be where it was painted.
  final ui.FragmentShader fallbackHorizontal;
  final ui.FragmentShader fallbackVertical;

  void dispose() {
    horizontal.dispose();
    vertical.dispose();
    edge.dispose();
    fallbackHorizontal.dispose();
    fallbackVertical.dispose();
  }
}

class _ProgressiveBlurState extends State<ProgressiveBlur> {
  _BlurShaders? _shaders;

  @override
  void initState() {
    super.initState();
    _makeShaders();
    if (_shaders == null && ui.ImageFilter.isShaderFilterSupported) {
      // Not pre-compiled yet — load, then rebuild with the shaders.
      ProgressiveBlur.preload().then((_) {
        if (mounted) {
          setState(_makeShaders);
        }
      });
    }
  }

  void _makeShaders() {
    final ui.FragmentProgram? p = ProgressiveBlur._program;
    if (p != null && _shaders == null) {
      _shaders = _BlurShaders(p);
    }
  }

  @override
  void dispose() {
    _shaders?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.maxSigma <= 0) {
      return const SizedBox.expand();
    }

    final _BlurShaders? shaders = _shaders;
    // Fallback — the shaders aren't ready yet, or the backend can't run shader
    // filters (Skia / web: isShaderFilterSupported == false). A single uniform
    // backdrop blur is a cheap stand-in; the translucent scrim above the bar
    // hides the harder bottom edge. Web/desktop have the headroom for it.
    if (shaders == null || !ui.ImageFilter.isShaderFilterSupported) {
      return ClipRect(
        child: BackdropFilter(
          // Replace, as on the shader path; see _RenderProgressiveBlur.paint.
          blendMode: BlendMode.src,
          filter: ui.ImageFilter.blur(sigmaX: widget.maxSigma * 0.6, sigmaY: widget.maxSigma * 0.6),
          child: const SizedBox.expand(),
        ),
      );
    }

    // The bound texture (and thus uSize, float indices 0,1) is the WHOLE
    // backdrop, not this widget — so the shader needs this widget's own
    // device-pixel rectangle to normalise the gradient over. Both halves of
    // that rectangle are resolved at PAINT time; see [_RenderProgressiveBlur].
    //
    // The ClipRect bounds what the filter WRITES — a backdrop filter otherwise
    // reaches up to the nearest ancestor clip, and the shader clamps its
    // gradient at the region's edges rather than stopping there, so an
    // unclipped band frosted the whole backdrop width. Under a Cupertino pop
    // that is the route being revealed, which is translated, not clipped.
    //
    // Runs only where shader image filters are supported; the default
    // `flutter test` backend has none, so tests reach it with `--enable-impeller`.
    return ClipRect(
      child: _ProgressiveBlurLayer(
        shaders: shaders,
        maxSigma: widget.maxSigma,
        falloff: widget.falloff,
        direction: widget.direction,
        devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
        child: const SizedBox.expand(),
      ),
    );
  }
}

/// The eight uniforms describing the blur region, in the order the program
/// declares them (float indices 2-9).
///
/// Pure, and public to tests, because the defect this replaced was a hard-coded
/// zero in the middle of a widget build. The shader path only runs where shader
/// image filters are supported, so this pins the arithmetic on every backend.
@visibleForTesting
List<double> progressiveBlurUniforms({
  required Offset origin,
  required Size size,
  required double devicePixelRatio,
  required double maxSigma,
  required double falloff,
  required ProgressiveBlurDirection direction,
  required double axis,
}) => <double>[
  maxSigma * devicePixelRatio,
  falloff,
  direction._uniform,
  axis, // 0 = horizontal, 1 = vertical, 2 = both at once
  origin.dx * devicePixelRatio,
  origin.dy * devicePixelRatio,
  size.width * devicePixelRatio,
  size.height * devicePixelRatio,
];

/// Sigma, in device pixels, from which the blur is computed at half
/// resolution. Below it text is still readable and would turn visibly softer.
const double _kHalfResolutionSigmaPx = 4.0;

/// Variance, in device pixels squared, that averaging 2x2 pixels (1/4) and
/// scaling back up bilinearly (2/3) add to the blur. The gaussian is narrowed
/// by it, so both resolutions come out equally soft.
const double _kHalfResolutionVariancePx = 0.92;

/// Stands for "no limit" in the uniforms that bound the taps. It fits in a
/// half-precision float, and the shader clamps it to the size of the pass.
const double _kUnboundedPx = 32768.0;

// Everything below runs only on the shader path, which `flutter test` reaches
// only with `--enable-impeller` (the default test backend has no shader image
// filters). The region maths is factored into [progressiveBlurUniforms] above so
// that it can be tested on any backend.

/// Applies the blur shader as a backdrop filter.
///
/// A render object rather than a [BackdropFilter] under a [LayoutBuilder]
/// because the region rectangle is only knowable — and only stays current — at
/// paint time. Two consequences fall out of that:
///
///  * The widget's offset within the backdrop layer changes whenever an
///    ancestor moves it: a sheet being dragged, a scroll, an animated inset.
///    When the move repaints this widget, an offset read at paint time is
///    current, while one read during build would be stale. When an ancestor
///    moves it by re-compositing a repaint boundary instead (route transitions
///    do this), paint doesn't run; [_RenderProgressiveBlur] then notices the
///    move when the frame is composited, see
///    [_RenderProgressiveBlur._checkAtComposite].
///  * Dropping the [LayoutBuilder] also lets a [ProgressiveBlur] sit under a
///    parent that asks for intrinsic dimensions, which LayoutBuilder refuses to
///    answer.
class _ProgressiveBlurLayer extends SingleChildRenderObjectWidget {
  const _ProgressiveBlurLayer({
    required this.shaders,
    required this.maxSigma,
    required this.falloff,
    required this.direction,
    required this.devicePixelRatio,
    required Widget super.child,
  });

  final _BlurShaders shaders;
  final double maxSigma;
  final double falloff;
  final ProgressiveBlurDirection direction;
  final double devicePixelRatio;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderProgressiveBlur(
    shaders: shaders,
    maxSigma: maxSigma,
    falloff: falloff,
    direction: direction,
    devicePixelRatio: devicePixelRatio,
  );

  @override
  void updateRenderObject(BuildContext context, _RenderProgressiveBlur renderObject) =>
      renderObject.update(
        shaders: shaders,
        maxSigma: maxSigma,
        falloff: falloff,
        direction: direction,
        devicePixelRatio: devicePixelRatio,
      );
}

/// A backdrop filter layer that lets [_RenderProgressiveBlur] look at the
/// finished layer tree before the layer goes into the scene.
///
/// The layer is added to the scene on every frame, even when nothing below its
/// parent changed. Otherwise an ancestor that only updates its own layer (an
/// [Opacity] that starts to fade, a route that moves a repaint boundary) would
/// reuse the retained copy, and the check would not run.
class _CheckedBackdropFilterLayer extends BackdropFilterLayer {
  void Function(_CheckedBackdropFilterLayer layer)? onComposite;

  @override
  bool get alwaysNeedsAddToScene => true;

  // A change of filter or blend mode needs no mark: the layer is added to the
  // scene on every frame anyway.
  @override
  void markNeedsAddToScene() {}

  @override
  void addToScene(ui.SceneBuilder builder) {
    onComposite?.call(this);
    super.addToScene(builder);
  }
}

/// Where a strip sits in the finished layer tree.
typedef _LayerPlacement = ({
  /// Whether the strip is drawn into a pass of its own instead of the root
  /// pass, so that its backdrop does not start at the origin of the view.
  bool nested,

  /// Whether every transform above the strip is a translation.
  bool translated,

  /// The strip's origin in physical pixels of the view, or null when
  /// [translated] is false.
  Offset? originPx,
});

class _RenderProgressiveBlur extends RenderProxyBox {
  _RenderProgressiveBlur({
    required this._shaders,
    required this._maxSigma,
    required this._falloff,
    required this._direction,
    required this._devicePixelRatio,
  });

  _BlurShaders _shaders;
  double _maxSigma;
  double _falloff;
  ProgressiveBlurDirection _direction;
  double _devicePixelRatio;

  /// One setter for the lot: every field arrives from the same widget on the
  /// same rebuild, so a single comparison is all the change detection this
  /// needs. The shaders are compared by identity — they are long-lived
  /// [ui.FragmentShader] instances owned by the [State], not values.
  void update({
    required _BlurShaders shaders,
    required double maxSigma,
    required double falloff,
    required ProgressiveBlurDirection direction,
    required double devicePixelRatio,
  }) {
    if (identical(_shaders, shaders) &&
        _maxSigma == maxSigma &&
        _falloff == falloff &&
        _direction == direction &&
        _devicePixelRatio == devicePixelRatio) {
      return;
    }
    _shaders = shaders;
    _maxSigma = maxSigma;
    _falloff = falloff;
    _direction = direction;
    _devicePixelRatio = devicePixelRatio;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => true;

  final LayerHandle<_CheckedBackdropFilterLayer> _blur = LayerHandle<_CheckedBackdropFilterLayer>();
  final LayerHandle<BackdropFilterLayer> _edgeBlur = LayerHandle<BackdropFilterLayer>();
  final LayerHandle<ClipRectLayer> _strongClip = LayerHandle<ClipRectLayer>();
  final LayerHandle<ClipRectLayer> _edgeClip = LayerHandle<ClipRectLayer>();
  BackdropKey? _backdropKey;

  /// What the last paint assumed about where the strip sits, and what the
  /// last composite found.
  bool _paintedExact = false;
  Offset _paintedOffset = Offset.zero;
  Offset _paintedOriginPx = Offset.zero;
  bool _nested = false;
  ui.ImageFilter? _fallbackFilter;
  Offset? _repaintedForMove;

  @override
  void dispose() {
    _blur.layer?.onComposite = null;
    _blur.layer = null;
    _edgeBlur.layer = null;
    _strongClip.layer = null;
    _edgeClip.layer = null;
    super.dispose();
  }

  /// The physical size of the view, or null if this strip is not in one.
  Size? _viewSizePx() {
    RenderObject? node = parent;
    while (node != null && node is! RenderView) {
      node = node.parent;
    }
    return node is RenderView ? node.flutterView.physicalSize : null;
  }

  /// Whether a logical pixel of this strip is a logical pixel of the view: no
  /// ancestor scales, rotates or skews it.
  bool _isOnlyTranslated() {
    final Matrix4 transform = getTransformTo(null);
    final Offset origin = MatrixUtils.transformPoint(transform, Offset.zero);
    final Offset x = MatrixUtils.transformPoint(transform, const Offset(1, 0)) - origin;
    final Offset y = MatrixUtils.transformPoint(transform, const Offset(0, 1)) - origin;
    const tolerance = 1e-6;
    return (x.dx - 1).abs() < tolerance &&
        x.dy.abs() < tolerance &&
        y.dx.abs() < tolerance &&
        (y.dy - 1).abs() < tolerance;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) {
      _blur.layer = null;
      _edgeBlur.layer = null;
      _strongClip.layer = null;
      _edgeClip.layer = null;
      return;
    }
    final double dpr = _devicePixelRatio;
    final double maxSigmaPx = _maxSigma * dpr;
    // The offset in the backdrop layer's own coordinate space — which is what
    // the shader's FlutterFragCoord() is expressed in, as long as the strip is
    // drawn into the root pass.
    final Offset origin = localToGlobal(Offset.zero);
    final Offset originPx = origin * dpr;
    final Size? viewPx = _viewSizePx();
    final bool exact = !_nested && viewPx != null && _isOnlyTranslated();

    // Where the blur is strong, nothing finer than a few pixels survives it, so
    // that part is blurred at half resolution: a quarter of the pixels in both
    // passes and half the taps for the same gaussian. Towards the sharp end
    // half resolution would soften text that is still readable, so the part of
    // the strip below [_kHalfResolutionSigmaPx] keeps the full resolution. Its
    // sigma is small enough to blur both axes in a single pass, which draws
    // straight into the layer. Both parts replace what is under them and meet
    // on a pixel border.
    //
    // The half-resolution texels are laid out along the pixels of the root
    // pass, so this needs the strip's exact place in it: it is only done in
    // the root pass and while no ancestor scales, rotates or skews the strip.
    final bool vertical =
        _direction == ProgressiveBlurDirection.topToBottom ||
        _direction == ProgressiveBlurDirection.bottomToTop;
    final bool strongFirst =
        _direction == ProgressiveBlurDirection.topToBottom ||
        _direction == ProgressiveBlurDirection.leftToRight;
    final double extent = vertical ? size.height : size.width;
    Rect strongPart = Offset.zero & size;
    ui.Rect edgePart = Rect.zero;
    var split = false;
    if (exact && ProgressiveBlur.debugHalfResolution && maxSigmaPx >= 2 * _kHalfResolutionSigmaPx) {
      // Length of the part whose sigma is at least the threshold, ending on an
      // even pixel of the pass so that it covers whole half-resolution texels.
      final double g = 1 - math.pow(_kHalfResolutionSigmaPx / maxSigmaPx, 1 / _falloff).toDouble();
      final double startPx = vertical ? originPx.dy : originPx.dx;
      final double length;
      if (strongFirst) {
        final double endPx = ((startPx + g * extent * dpr) / 2).round() * 2.0;
        length = ((endPx - startPx) / dpr).clamp(0.0, extent);
      } else {
        final double endPx = startPx + extent * dpr;
        final double beginPx = ((endPx - g * extent * dpr) / 2).round() * 2.0;
        length = ((endPx - beginPx) / dpr).clamp(0.0, extent);
      }
      final double cut = strongFirst ? length : extent - length;
      final before = vertical
          ? Rect.fromLTRB(0, 0, size.width, cut)
          : Rect.fromLTRB(0, 0, cut, size.height);
      final after = vertical
          ? Rect.fromLTRB(0, cut, size.width, size.height)
          : Rect.fromLTRB(cut, 0, size.width, size.height);
      strongPart = strongFirst ? before : after;
      edgePart = strongFirst ? after : before;
      // The cut lands on an even pixel, so a very short strip can leave one
      // part with nothing in it. A layer for no pixels is not worth pushing,
      // and the whole strip is then one pass as before.
      final double shortest = 2 / dpr - 1e-6;
      final double strongLength = vertical ? strongPart.height : strongPart.width;
      final double edgeLength = vertical ? edgePart.height : edgePart.width;
      split = strongLength >= shortest && edgeLength >= shortest;
      if (!split) {
        strongPart = Offset.zero & size;
        edgePart = Rect.zero;
      }
    }

    final _BlurShaders s = _shaders;
    final ui.ImageFilter filter;
    if (split) {
      // The half-size copy holds whole texels up to the last even pixel of
      // the view; with an odd size the last texel is half content and half
      // nothing, and no tap may read it.
      final passEndPx = Offset(viewPx!.width, viewPx.height);
      final contentMaxPx = Offset(
        (viewPx.width / 2).floorToDouble() * 2,
        (viewPx.height / 2).floorToDouble() * 2,
      );
      for (final (ui.FragmentShader shader, double axis) in <(ui.FragmentShader, double)>[
        (s.horizontal, 0),
        (s.vertical, 1),
      ]) {
        _configure(
          shader,
          axis,
          origin,
          scale: 0.5,
          contentMaxPx: contentMaxPx,
          passEndPx: passEndPx,
          pairTaps: true,
          skipOutside: true,
        );
      }
      // Halve the backdrop, blur it, and bring the result back to size. The
      // matrices count in this layer's coordinates and scale about the point
      // that is pixel (0, 0) of the pass, so one texel of the half-size copy
      // covers two whole pixels of the pass, as the uniforms assume.
      final Offset zero = offset - origin;
      // Scaled back up, the result lands one pixel to the right of and below
      // its place (the same at 1x, 2x and 3x), so it is moved back by it.
      final double back = -1 / dpr;
      filter = ui.ImageFilter.compose(
        outer: ui.ImageFilter.matrix(
          (Matrix4.translationValues(zero.dx + back, zero.dy + back, 0)
                ..scaleByDouble(2, 2, 1, 1)
                ..translateByDouble(-zero.dx, -zero.dy, 0, 1))
              .storage,
          filterQuality: ui.FilterQuality.low,
        ),
        inner: ui.ImageFilter.compose(
          outer: _passes(s.horizontal, s.vertical),
          inner: ui.ImageFilter.matrix(
            (Matrix4.translationValues(zero.dx, zero.dy, 0)
                  ..scaleByDouble(0.5, 0.5, 1, 1)
                  ..translateByDouble(-zero.dx, -zero.dy, 0, 1))
                .storage,
            filterQuality: ui.FilterQuality.low,
          ),
        ),
      );
      // Blurs both axes at once, straight into the layer, so it reads nothing
      // beyond itself.
      _configure(s.edge, 2, origin, pairTaps: true, skipOutside: true);
    } else {
      _configure(
        s.horizontal,
        0,
        origin,
        pairTaps: ProgressiveBlur.debugEveryTexel,
        skipOutside: exact,
      );
      _configure(
        s.vertical,
        1,
        origin,
        pairTaps: ProgressiveBlur.debugEveryTexel,
        skipOutside: exact,
      );
      filter = _passes(s.horizontal, s.vertical);
    }
    _configure(s.fallbackHorizontal, 0, origin, pairTaps: ProgressiveBlur.debugEveryTexel);
    _configure(s.fallbackVertical, 1, origin, pairTaps: ProgressiveBlur.debugEveryTexel);
    _fallbackFilter = _passes(s.fallbackHorizontal, s.fallbackVertical);
    _paintedExact = exact;
    _paintedOffset = offset;
    _paintedOriginPx = originPx;

    // The blurred copy replaces what is under it. In a layer that starts out
    // transparent (a clip with Clip.antiAliasWithSaveLayer, as some modal
    // sheets use), the blur of sparse content such as text is translucent, and
    // drawn over that content it left the sharp glyphs visible.
    final _CheckedBackdropFilterLayer blur = (_blur.layer ??= _CheckedBackdropFilterLayer())
      ..onComposite = _checkAtComposite
      ..blendMode = BlendMode.src
      ..filter = filter;
    if (!split) {
      _strongClip.layer = null;
      _edgeClip.layer = null;
      _edgeBlur.layer = null;
      blur.backdropKey = null;
      context.pushLayer(blur, super.paint, offset);
      return;
    }
    // Both parts have to blur the same backdrop, not one the result of the
    // other, so they share a key.
    final BackdropKey key = _backdropKey ??= BackdropKey();
    blur.backdropKey = key;
    final BackdropFilterLayer edgeBlur = (_edgeBlur.layer ??= BackdropFilterLayer())
      ..backdropKey = key
      ..blendMode = BlendMode.src
      ..filter = ui.ImageFilter.shader(s.edge, filterQuality: ui.FilterQuality.low);
    _strongClip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      strongPart,
      (PaintingContext context, Offset offset) => context.pushLayer(blur, super.paint, offset),
      oldLayer: _strongClip.layer,
    );
    _edgeClip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      edgePart,
      (PaintingContext context, Offset offset) =>
          context.pushLayer(edgeBlur, _paintNothing, offset),
      oldLayer: _edgeClip.layer,
    );
  }

  // The edge part only blurs the backdrop. The child is painted once, in the
  // strong part, and nothing of it is lost here: [ProgressiveBlur] has no
  // `child` of its own, and the child of this render object is the
  // `SizedBox.expand()` from its build method, which paints nothing. Painting
  // the child in both parts would add its layers to the tree twice. Should
  // [ProgressiveBlur] ever take a child, paint it once, on top of both parts.
  static void _paintNothing(PaintingContext context, Offset offset) {}

  /// The two single-axis passes: horizontal (inner) then vertical (outer), a
  /// clean 2-D gaussian. Linear filtering lets a tap read the two texels it
  /// sits between.
  static ui.ImageFilter _passes(ui.FragmentShader horizontal, ui.FragmentShader vertical) =>
      ui.ImageFilter.compose(
        outer: ui.ImageFilter.shader(vertical, filterQuality: ui.FilterQuality.low),
        inner: ui.ImageFilter.shader(horizontal, filterQuality: ui.FilterQuality.low),
      );

  void _configure(
    ui.FragmentShader shader,
    double axis,
    Offset origin, {
    double scale = 1,
    Offset contentMaxPx = const Offset(_kUnboundedPx, _kUnboundedPx),
    Offset passEndPx = const Offset(_kUnboundedPx, _kUnboundedPx),
    bool pairTaps = false,
    bool skipOutside = false,
  }) {
    final List<double> region = progressiveBlurUniforms(
      origin: origin,
      size: size,
      devicePixelRatio: _devicePixelRatio,
      maxSigma: _maxSigma,
      falloff: _falloff,
      direction: _direction,
      axis: axis,
    );
    // On the half-size copy the shader counts in its texels: the sigma and the
    // region (float indices 2 and 6-9) scale with it.
    for (var i = 0; i < region.length; i++) {
      final bool length = i == 0 || i >= 4;
      shader.setFloat(2 + i, length ? region[i] * scale : region[i]);
    }
    shader
      ..setFloat(10, contentMaxPx.dx * scale)
      ..setFloat(11, contentMaxPx.dy * scale)
      ..setFloat(12, scale < 1 ? _kHalfResolutionVariancePx * scale * scale : 0)
      ..setFloat(13, scale)
      ..setFloat(14, passEndPx.dx * scale)
      ..setFloat(15, passEndPx.dy * scale)
      ..setFloat(16, pairTaps ? 1 : 0)
      // The region is only known in pixels of the pass while the strip sits
      // exactly where it was painted. The fallback blurs the whole backdrop.
      ..setFloat(17, skipOutside && ProgressiveBlur.debugSkipOutside ? 1 : 0);
  }

  /// Where [layer] sits in the finished layer tree, for a strip painted at
  /// [offset] in the coordinates of the layer that holds it.
  static _LayerPlacement _placement(Layer layer, Offset offset) {
    var nested = false;
    var translated = true;
    var point = offset;
    ContainerLayer? node = layer.parent;
    while (node != null) {
      final ContainerLayer? parent = node.parent;
      if (parent == null) {
        // The root layer maps logical pixels of the view to physical ones.
        if (node is TransformLayer && translated) {
          point = MatrixUtils.transformPoint(node.transform ?? Matrix4.identity(), point);
        }
        break;
      }
      switch (node) {
        case FollowerLayer():
          translated = false;
        case TransformLayer(:final Matrix4? transform):
          if (transform != null && MatrixUtils.getAsTranslation(transform) == null) {
            translated = false;
          } else if (transform != null) {
            point = node.offset + MatrixUtils.transformPoint(transform, point);
          } else {
            point += node.offset;
          }
        case OpacityLayer(:final int? alpha):
          if (alpha != null && alpha < 255) {
            nested = true;
          }
          point += node.offset;
        case ImageFilterLayer():
          nested = true;
          point += node.offset;
        case OffsetLayer():
          point += node.offset;
        case ShaderMaskLayer() || ColorFilterLayer() || BackdropFilterLayer():
          nested = true;
        case ClipRectLayer(:final Clip clipBehavior) ||
            ClipRRectLayer(:final Clip clipBehavior) ||
            ClipRSuperellipseLayer(:final Clip clipBehavior) ||
            ClipPathLayer(:final Clip clipBehavior):
          if (clipBehavior == Clip.antiAliasWithSaveLayer) {
            nested = true;
          }
        default:
          break;
      }
      node = parent;
    }
    return (nested: nested, translated: translated, originPx: translated ? point : null);
  }

  /// Checks, while the frame is composited, whether the strip is still where
  /// the last paint measured it.
  ///
  /// An ancestor can move the strip, or put it into a pass of its own, without
  /// painting it again: a route transition re-composites a repaint boundary,
  /// and an [Opacity] that starts to fade only pushes a new layer. If the
  /// strip is not where it was painted, this frame falls back to the full
  /// resolution blur (which needs no exact place in the pass) and the strip is
  /// painted again for the next one.
  void _checkAtComposite(_CheckedBackdropFilterLayer layer) {
    if (!attached) {
      return;
    }
    final _LayerPlacement placement = _placement(layer, _paintedOffset);
    final bool canBeExact = !placement.nested && placement.translated;
    final Offset? originPx = placement.originPx;
    final Offset? moved = originPx == null ? null : originPx - _paintedOriginPx;
    final bool hasMoved = moved != null && moved.distance > 0.01;
    if (_paintedExact && (!canBeExact || hasMoved)) {
      layer.filter = _fallbackFilter;
      _edgeBlur.layer?.filter = _fallbackFilter;
    }
    final bool wasNested = _nested;
    _nested = !canBeExact;
    bool repaint = _paintedExact && !canBeExact;
    // Upgrade a strip that was painted while it sat in a pass of its own.
    repaint |= wasNested && canBeExact;
    // Follow a move, unless the same move was already followed once and is
    // still there: then this frame's placement doesn't match what paint
    // measures, and painting again would not change it.
    if (hasMoved && moved != _repaintedForMove) {
      _repaintedForMove = moved;
      repaint = true;
    } else if (!hasMoved) {
      _repaintedForMove = null;
    }
    if (!repaint) {
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (attached) {
        markNeedsPaint();
      }
    }, debugLabel: 'ProgressiveBlur.checkAtComposite');
  }
}
