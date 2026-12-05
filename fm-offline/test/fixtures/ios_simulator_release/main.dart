import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

void main() {
  var assertions = false;
  assert(assertions = true);
  if (assertions)
    throw StateError('Release probe unexpectedly enabled assertions');
  print(
    'FM_SIM_RELEASE_DART version=${Platform.version} assertions=$assertions',
  );
  var rendered = false;
  ui.PlatformDispatcher.instance.onBeginFrame = (_) {
    final view = ui.PlatformDispatcher.instance.implicitView!;
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xff276749), ui.BlendMode.src);
    final scene =
        (ui.SceneBuilder()..addPicture(ui.Offset.zero, recorder.endRecording()))
            .build();
    view.render(scene);
    scene.dispose();
    if (!rendered) {
      rendered = true;
      print('FM_SIM_RELEASE_FRAME');
    }
  };
  ui.PlatformDispatcher.instance.onMetricsChanged =
      ui.PlatformDispatcher.instance.scheduleFrame;
  ui.PlatformDispatcher.instance.scheduleFrame();
  Timer(const Duration(seconds: 1), () {
    final bytes = Uint8List.fromList(utf8.encode('release-aot-channel'));
    ui.PlatformDispatcher.instance.sendPlatformMessage(
      'fm/release-probe',
      ByteData.sublistView(bytes),
      (reply) {
        if (reply == null ||
            utf8.decode(
                  reply.buffer.asUint8List(
                    reply.offsetInBytes,
                    reply.lengthInBytes,
                  ),
                ) !=
                'release-aot-channel') {
          throw StateError('Native channel round trip failed');
        }
        print('FM_SIM_RELEASE_CHANNEL_OK');
      },
    );
  });
}
