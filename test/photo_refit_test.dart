import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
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

  testWidgets('one swipe turns the page at any screen width', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final stuck = <double>[];
    for (var width = 300.0; width < 460; width += 7) {
      tester.view.physicalSize = Size(width, 900);
      final pages = PageController();
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: PhotoViewGallery.builder(
          key: ValueKey(width),
          pageController: pages,
          itemCount: 2,
          builder: (_, __) => PhotoViewGalleryPageOptions.customChild(
            childSize: const Size(2999, 4001),
            initialScale: photoFit,
            minScale: photoFit,
            maxScale: PhotoViewComputedScale.covered * 4,
            child: const SizedBox.expand(),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.fling(
          find.byType(PhotoViewGallery), Offset(-width * 0.7, 0), 2000);
      await tester.pumpAndSettle();
      if (pages.page != 1) stuck.add(width);
      pages.dispose();
    }
    expect(stuck, isEmpty);
  });
}
