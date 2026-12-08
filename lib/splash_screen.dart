import 'package:flutter/material.dart';

/// Gradient splash shown by Flutter while Firebase is starting up.
/// It continues from Android's own splash (solid amber), so the logo size and
/// position are kept close to it.
class SplashScreen extends StatelessWidget {
  const SplashScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color(0xFFFBBF24), // lighter amber
                Color(0xFFF59E0B), // Bloominous amber (same as Android splash)
                Color(0xFFD97706), // deeper amber
              ],
            ),
          ),
          // SizedBox.expand makes the gradient cover the whole screen.
          child: SizedBox.expand(
            child: Center(child: _SplashLogo()),
          ),
        ),
      ),
    );
  }
}

/// The cream circle with the logo inside, plus a light that slides across it.
/// It is a StatefulWidget because an animation has to remember where it is.
class _SplashLogo extends StatefulWidget {
  const _SplashLogo();

  @override
  State<_SplashLogo> createState() => _SplashLogoState();
}

class _SplashLogoState extends State<_SplashLogo>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    // One slow sweep that takes 2.5 seconds.
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2500),
    );
    // Wait for Android's splash to fade away, then play the shine once.
    Future.delayed(const Duration(milliseconds: 500), () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void dispose() {
    _controller.dispose(); // stop the animation when the splash goes away
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        // easeInOutSine starts and ends gently, without long pauses.
        final progress = Curves.easeInOutSine.transform(_controller.value);
        // The shine travels from -0.1 (just before the logo) to 1.1 (just past).
        final slide = -0.1 + (progress * 1.2);

        return ShaderMask(
          // srcATop paints the shine only on the circle, not around it.
          blendMode: BlendMode.srcATop,
          shaderCallback: (Rect bounds) {
            return LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: const [
                Color(0x00FFE08A), // see-through
                Color(0xE6FFE08A), // light gold, shows on both cream and black
                Color(0x00FFE08A), // see-through
              ],
              stops: [
                (slide - 0.25).clamp(0.0, 1.0),
                slide.clamp(0.0, 1.0),
                (slide + 0.25).clamp(0.0, 1.0),
              ],
            ).createShader(bounds);
          },
          child: child,
        );
      },
      // Built once, then reused on every animation frame.
      child: Container(
        width: 160,
        height: 160,
        alignment: Alignment.center,
        decoration: const BoxDecoration(
          color: Color(0xFFFFFDF7), // cream
          shape: BoxShape.circle,
        ),
        child: ClipOval(
          child: Image.asset(
            'assets/images/logo.jpg',
            width: 152,
            height: 152,
            fit: BoxFit.cover,
          ),
        ),
      ),
    );
  }
}
