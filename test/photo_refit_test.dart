import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_view/photo_view.dart';
import 'package:filebrowser_mobile/src/ui/image_gallery_screen.dart';

void main() {
  const landscape = Size(900, 400);
  const portrait = Size(400, 900);
  const photo = Size(300, 200);

  late PhotoViewController controller;
  late PhotoViewScaleStateController scaleState;

  Widget view(Size screen, Size child) => Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox.fromSize(
            size: screen,
            child: PhotoView.customChild(
              controller: controller,
              scaleStateController: scaleState,
              childSize: child,
              minScale: PhotoViewComputedScale.contained,
              maxScale: PhotoViewComputedScale.covered * 4,
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );

  double contained(Size screen, Size child) =>
      (screen.width / child.width) < (screen.height / child.height)
          ? screen.width / child.width
          : screen.height / child.height;

  setUp(() {
    controller = PhotoViewController();
    scaleState = PhotoViewScaleStateController();
  });

  Future<void> start(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(view(landscape, photo));
    await tester.pumpAndSettle();
    expect(controller.scale, contained(landscape, photo));
  }

  testWidgets('turned photo fills a screen that cannot turn (car)',
      (tester) async {
    await start(tester);
    refitPhoto(controller, scaleState);
    await tester.pumpWidget(view(landscape, photo.flipped));
    await tester.pumpAndSettle();
    expect(controller.scale, contained(landscape, photo.flipped));
  });

  testWidgets('turned photo fills the screen that turns after it (phone)',
      (tester) async {
    await start(tester);
    refitPhoto(controller, scaleState);
    await tester.pumpWidget(view(landscape, photo.flipped));
    await tester.pumpAndSettle();
    await tester.pumpWidget(view(portrait, photo.flipped));
    await tester.pumpAndSettle();
    expect(controller.scale, contained(portrait, photo.flipped));
  });
}
