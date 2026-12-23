import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  // This widget is the root of your application.
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HideTile',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF6C4DF6),
        brightness: Brightness.dark,
      ),
      home: const CameraScreen(),
    );
  }
}

// ---------------- FIXED SHUFFLE PATTERN ----------------
// Never change these two values after release, otherwise
// previously shuffled images cannot be restored.
const int kGrid = 40;
const int kSeed = 0x5A17C3E9;

List<int> fixedPattern() {
  var s = kSeed;
  final p = List<int>.generate(kGrid * kGrid, (i) => i);
  for (var i = p.length - 1; i > 0; i--) {
    s ^= (s << 13) & 0xFFFFFFFF; // own PRNG: same result on every device
    s ^= s >> 17;
    s ^= (s << 5) & 0xFFFFFFFF;
    final j = s % (i + 1);
    final t = p[i];
    p[i] = p[j];
    p[j] = t;
  }
  return p;
}

// Runs in a background isolate so the UI does not freeze.
Uint8List transform((Uint8List, bool) job) {
  final (bytes, unshuffle) = job;
  var src = img.decodeImage(bytes);
  if (src == null) throw Exception('Unsupported image format');
  src = img.bakeOrientation(src);
  src = src.convert(
    format: img.Format.uint8,
    numChannels: src.hasAlpha ? 4 : 3,
  );

  final out = src.clone(); // leftover edge pixels stay where they are
  final tw = src.width ~/ kGrid, th = src.height ~/ kGrid;
  final p = fixedPattern();

  for (var i = 0; i < p.length; i++) {
    final from = unshuffle ? i : p[i];
    final to = unshuffle ? p[i] : i;
    final sx = (from % kGrid) * tw, sy = (from ~/ kGrid) * th;
    final dx = (to % kGrid) * tw, dy = (to ~/ kGrid) * th;
    for (var y = 0; y < th; y++) {
      for (var x = 0; x < tw; x++) {
        out.setPixel(dx + x, dy + y, src.getPixel(sx + x, sy + y));
      }
    }
  }
  // PNG is lossless, so the image can be restored exactly.
  return img.encodePng(out, level: 3);
}

class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});
  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen>
    with WidgetsBindingObserver {
  CameraController? _camera;
  CameraLensDirection _lens = CameraLensDirection.back;
  bool _starting = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startCamera(); // camera opens as soon as the app opens
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _camera?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive && _camera != null) {
      final old = _camera;
      setState(() => _camera = null);
      old?.dispose();
    } else if (state == AppLifecycleState.resumed && _camera == null) {
      _startCamera();
    }
  }

  Future<void> _startCamera() async {
    if (_starting) return;
    _starting = true;
    try {
      final cameras = await availableCameras();
      final selected = cameras.firstWhere(
        (c) => c.lensDirection == _lens,
        orElse: () => cameras.first,
      );
      final controller = CameraController(
        selected,
        ResolutionPreset.veryHigh,
        enableAudio: false,
      );
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _camera = controller;
        _error = null;
      });
    } catch (e) {
      if (mounted) {
        setState(
          () =>
              _error = 'Camera not available. Allow camera access in Settings.',
        );
      }
    } finally {
      _starting = false;
    }
  }

  Future<void> _flipCamera() async {
    if (_starting || _busy) return;
    _lens = _lens == CameraLensDirection.back
        ? CameraLensDirection.front
        : CameraLensDirection.back;
    final old = _camera;
    setState(() => _camera = null);
    await old?.dispose();
    await _startCamera();
  }

  Future<void> _capture() async {
    final camera = _camera;
    if (camera == null || _busy) return;
    try {
      final shot = await camera.takePicture();
      final bytes = await shot.readAsBytes();
      final choice = await _ask(bytes, 'Save', Icons.download_rounded);
      if (choice == null) return;
      await _run(() async {
        final data = choice ? await compute(transform, (bytes, false)) : bytes;
        await _save(data);
        _toast(choice ? 'Shuffled and saved to gallery' : 'Saved to gallery');
      });
    } catch (e) {
      _toast('Could not capture the photo. Try again.');
    }
  }

  Future<void> _openGallery() async {
    if (_busy) return;
    final file = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    final choice = await _ask(bytes, 'Unshuffle', Icons.grid_off_rounded);
    if (choice == null) return;
    await _run(() async {
      final data = await compute(transform, (bytes, !choice));
      if (choice) {
        await _save(data);
        _toast('Shuffled and saved to gallery');
      } else if (mounted) {
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => ViewScreen(data)),
        );
      }
    });
  }

  Future<void> _run(Future<void> Function() task) async {
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      await task();
    } catch (e) {
      _toast('Failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save(Uint8List data) async {
    if (!await Gal.hasPermission() && !await Gal.requestPermission()) {
      throw Exception('Gallery permission denied');
    }
    await Gal.putImageBytes(
      data,
      name: 'shuffice_${DateTime.now().millisecondsSinceEpoch}',
    );
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // true = Shuffle & save, false = second option, null = closed
  Future<bool?> _ask(Uint8List preview, String second, IconData icon) {
    if (!mounted) return Future.value(null);
    const size = Size.fromHeight(52);
    return showDialog<bool>(
      context: context,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: Image.memory(preview, height: 280, fit: BoxFit.contain),
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: size),
                onPressed: () => Navigator.pop(ctx, true),
                icon: const Icon(Icons.shuffle_rounded),
                label: const Text('Shuffle & save'),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: size),
                onPressed: () => Navigator.pop(ctx, false),
                icon: Icon(icon),
                label: Text(second),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final camera = _camera;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: camera != null
                ? CameraPreview(camera)
                : _error != null
                ? Padding(
                    padding: const EdgeInsets.all(32),
                    child: Text(_error!, textAlign: TextAlign.center),
                  )
                : const CircularProgressIndicator(),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 24),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    // LEFT: turn camera
                    IconButton.filledTonal(
                      iconSize: 28,
                      tooltip: 'Turn camera',
                      onPressed: _flipCamera,
                      icon: const Icon(Icons.cameraswitch_rounded),
                    ),
                    // CENTER: capture
                    GestureDetector(
                      onTap: _capture,
                      child: Container(
                        width: 78,
                        height: 78,
                        padding: const EdgeInsets.all(5),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 4),
                        ),
                        child: const DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                    ),
                    // RIGHT: gallery
                    IconButton.filledTonal(
                      iconSize: 28,
                      tooltip: 'Gallery',
                      onPressed: _openGallery,
                      icon: const Icon(Icons.photo_library_rounded),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_busy)
            const ColoredBox(
              color: Colors.black54,
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }
}

// Shows the restored original image (pinch to zoom).
class ViewScreen extends StatelessWidget {
  const ViewScreen(this.data, {super.key});
  final Uint8List data;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Original image')),
    body: Center(child: InteractiveViewer(child: Image.memory(data))),
  );
}
