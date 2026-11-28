import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

const accent = Color(0xFF6CC4FF);
List<CameraDescription> cams = [];

/// Matriks warna 4x5: saturasi, kontras, kecerahan, dan tint RGB.
List<double> mat({double s = 1, double c = 1, double b = 0, double r = 0, double g = 0, double bl = 0}) {
  const lr = .2126, lg = .7152, lb = .0722;
  final o = 128 * (1 - c) + b * 255;
  return [
    c * (lr * (1 - s) + s), c * lg * (1 - s), c * lb * (1 - s), 0, o + r,
    c * lr * (1 - s), c * (lg * (1 - s) + s), c * lb * (1 - s), 0, o + g,
    c * lr * (1 - s), c * lg * (1 - s), c * (lb * (1 - s) + s), 0, o + bl,
    0, 0, 0, 1, 0,
  ];
}

class Preset {
  final String name;
  final List<double> m;
  Preset(this.name, this.m);
}

final presets = [
  Preset('Jernih', mat(s: 1.15, c: 1.1, b: .02)),
  Preset('Normal', mat()),
  Preset('Vivid', mat(s: 1.5, c: 1.18)),
  Preset('Sinema', mat(s: .85, c: 1.2, b: -.03, r: 8, bl: -6)),
  Preset('Hangat', mat(s: 1.25, r: 14, bl: -14)),
  Preset('Dingin', mat(r: -10, bl: 14)),
  Preset('Hitam Putih', mat(s: 0, c: 1.2)),
  Preset('Vintage', mat(s: .75, c: .9, b: .04, r: 18, g: 8, bl: -14)),
  Preset('Malam', mat(s: 1.1, c: 1.1, b: .14)),
];

/// Terapkan preset ke foto resolusi penuh (jalan di isolate).
Uint8List _filterJpg(Map<String, Object> a) {
  var im = img.decodeImage(a['b'] as Uint8List)!;
  im = img.bakeOrientation(im);
  final m = (a['m'] as List).cast<double>();
  for (final p in im) {
    final r = p.r.toDouble(), g = p.g.toDouble(), b = p.b.toDouble();
    p.r = (m[0] * r + m[1] * g + m[2] * b + m[4]).clamp(0, 255);
    p.g = (m[5] * r + m[6] * g + m[7] * b + m[9]).clamp(0, 255);
    p.b = (m[10] * r + m[11] * g + m[12] * b + m[14]).clamp(0, 255);
  }
  return Uint8List.fromList(img.encodeJpg(im, quality: 95));
}

/// Stabilkan video setelah rekam memakai filter deshake FFmpeg.
Future<String> _stabilize(String inp) async {
  final out = inp.replaceFirst(RegExp(r'\.\w+$'), '_stab.mp4');
  for (final enc in ['-c:v h264_mediacodec -b:v 20M', '-c:v mpeg4 -q:v 3']) {
    try {
      final s = await FFmpegKit.execute(
          '-y -i "$inp" -vf deshake=rx=32:ry=32:edge=mirror $enc -c:a aac -b:a 192k "$out"');
      final rc = await s.getReturnCode();
      if (ReturnCode.isSuccess(rc) && File(out).existsSync()) return out;
    } catch (_) {}
  }
  return inp;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light);
  try {
    cams = await availableCameras();
  } catch (_) {}
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'Kamera Jernih',
    theme: ThemeData.dark(useMaterial3: true).copyWith(scaffoldBackgroundColor: Colors.black),
    home: const CamPage(),
  ));
}

class CamPage extends StatefulWidget {
  const CamPage({super.key});
  @override
  State<CamPage> createState() => _S();
}

class _S extends State<CamPage> with WidgetsBindingObserver {
  static const _res = [ResolutionPreset.high, ResolutionPreset.veryHigh, ResolutionPreset.ultraHigh];
  static const _resName = ['HD', 'Full HD', '4K'];

  CameraController? c;
  bool front = false, grid = false, torch = false, video = false, rec = false, busy = false, stab = false;
  bool _opening = false;
  int lens = 0, preset = 0, timer = 0, res = 1, count = 0, recSec = 0;
  double zoom = 1, minZ = 1, maxZ = 1, _base = 1;
  String? msg, thumb, err;
  Timer? _rt, _mt;

  List<CameraDescription> get backs => cams.where((e) => e.lensDirection == CameraLensDirection.back).toList();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _rt?.cancel();
    _mt?.cancel();
    c?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.paused && !rec && !busy) {
      c?.dispose();
      setState(() => c = null);
    } else if (s == AppLifecycleState.resumed && c == null && !_opening) {
      _start();
    }
  }

  void toast(String t, [int ms = 3000]) {
    if (!mounted) return;
    setState(() => msg = t);
    _mt?.cancel();
    _mt = Timer(Duration(milliseconds: ms), () {
      if (mounted) setState(() => msg = null);
    });
  }

  Future<void> _start() async {
    if (cams.isEmpty) {
      setState(() => err = 'Kamera tidak ditemukan di perangkat ini.');
      return;
    }
    final b = backs;
    CameraDescription d;
    if (front) {
      d = cams.firstWhere((e) => e.lensDirection == CameraLensDirection.front, orElse: () => cams.first);
    } else {
      d = b.isNotEmpty ? b[lens % b.length] : cams.first;
    }
    await _open(d);
  }

  Future<void> _open(CameraDescription d) async {
    if (_opening) return;
    _opening = true;
    final old = c;
    if (mounted) setState(() => c = null);
    await old?.dispose();
    final n = CameraController(d, _res[res], enableAudio: true);
    try {
      await n.initialize();
      minZ = await n.getMinZoomLevel();
      maxZ = await n.getMaxZoomLevel();
      zoom = math.max(minZ, math.min(1.0, maxZ));
      torch = false;
      await n.setFlashMode(FlashMode.off);
      if (mounted) {
        setState(() {
          c = n;
          err = null;
        });
      } else {
        await n.dispose();
      }
    } on CameraException catch (e) {
      if (mounted) setState(() => err = 'Kamera gagal dibuka (${e.code}). Pastikan izin kamera dan mikrofon aktif.');
    }
    _opening = false;
  }

  Future<void> setZ(double z) async {
    final uwLens = !front && lens != 0;
    if (z >= 1 && uwLens) {
      lens = 0;
      await _start();
    }
    final n = c;
    if (n == null) return;
    if (z < minZ - .01) {
      final b = backs;
      if (!front && b.length > 1) {
        lens = (lens + 1) % b.length;
        await _start();
        toast('Lensa belakang ${lens + 1} dari ${b.length}. Jika belum paling lebar, tekan 0.6x lagi.', 5000);
      } else {
        toast('Lensa ultra lebar tidak terdeteksi di perangkat ini.');
      }
      return;
    }
    z = math.min(math.max(z, minZ), maxZ);
    await n.setZoomLevel(z);
    if (mounted) setState(() => zoom = z);
  }

  bool zOn(double z) {
    final uw = !front && lens != 0;
    if (z == .6) return zoom < .65 || (uw && zoom < 1.05);
    return (zoom - z).abs() < .05 && !(z == 1 && uw);
  }

  Future<void> shoot() async {
    final n = c;
    if (n == null || busy) return;
    if (timer > 0) {
      for (var i = timer; i > 0; i--) {
        setState(() => count = i);
        await Future.delayed(const Duration(seconds: 1));
      }
      setState(() => count = 0);
    }
    setState(() => busy = true);
    try {
      final f = await n.takePicture();
      var bytes = await f.readAsBytes();
      if (preset != 1) bytes = await compute(_filterJpg, <String, Object>{'b': bytes, 'm': presets[preset].m});
      final dir = await getTemporaryDirectory();
      final p = '${dir.path}/IMG_${DateTime.now().millisecondsSinceEpoch}.jpg';
      await File(p).writeAsBytes(bytes);
      await Gal.putImage(p, album: 'Kamera Jernih');
      if (mounted) setState(() => thumb = p);
      toast('Foto tersimpan di galeri');
    } catch (e) {
      toast('Gagal mengambil foto: $e', 5000);
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> toggleRec() async {
    final n = c;
    if (n == null) return;
    try {
      if (!rec) {
        await n.startVideoRecording();
        recSec = 0;
        _rt = Timer.periodic(const Duration(seconds: 1), (_) => setState(() => recSec++));
        setState(() => rec = true);
      } else {
        _rt?.cancel();
        final f = await n.stopVideoRecording();
        setState(() {
          rec = false;
          busy = true;
        });
        var path = f.path;
        if (stab) {
          toast('Menstabilkan video, mohon tunggu...', 60000);
          path = await _stabilize(path);
        }
        await Gal.putVideo(path, album: 'Kamera Jernih');
        toast(stab && path != f.path ? 'Video stabil tersimpan di galeri' : 'Video tersimpan di galeri');
      }
    } catch (e) {
      toast('Gagal merekam: $e', 5000);
      if (mounted) setState(() => rec = false);
    }
    if (mounted) setState(() => busy = false);
  }

  Widget chip(String t, bool on, VoidCallback f) => GestureDetector(
        onTap: f,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xCC101214),
            border: Border.all(color: on ? accent : Colors.white24),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(t, style: TextStyle(color: on ? accent : Colors.white, fontSize: 13)),
        ),
      );

  Widget _preview(CameraController n) {
    return AspectRatio(
      aspectRatio: 1 / n.value.aspectRatio,
      child: LayoutBuilder(
        builder: (ctx, cs) => GestureDetector(
          onScaleStart: (_) => _base = zoom,
          onScaleUpdate: (d) {
            final z = math.min(math.max(_base * d.scale, minZ), maxZ);
            n.setZoomLevel(z);
            setState(() => zoom = z);
          },
          onTapUp: (d) {
            final o = Offset(d.localPosition.dx / cs.maxWidth, d.localPosition.dy / cs.maxHeight);
            n.setFocusPoint(o);
            n.setExposurePoint(o);
          },
          child: ColorFiltered(colorFilter: ColorFilter.matrix(presets[preset].m), child: CameraPreview(n)),
        ),
      ),
    );
  }

  Widget _wait() => err != null
      ? Padding(
          padding: const EdgeInsets.all(28),
          child: Text(err!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 15)))
      : Image.asset('assets/logo.png', width: 96);

  void _settings() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF0E1013),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Resolusi', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 10),
          Wrap(spacing: 8, children: [
            for (var i = 0; i < 3; i++)
              ChoiceChip(
                label: Text(_resName[i]),
                selected: res == i,
                onSelected: (_) {
                  res = i;
                  Navigator.pop(ctx);
                  _start();
                },
              ),
          ]),
          const SizedBox(height: 14),
          const Text(
            'Preset berlaku di pratinjau dan foto. Stabilisator diproses setelah video selesai direkam.',
            style: TextStyle(color: Colors.white60, fontSize: 12),
          ),
        ]),
      ),
    );
  }

  void _viewThumb() {
    final t = thumb;
    if (t == null) return toast('Belum ada foto. Hasil tersimpan di galeri HP.');
    showDialog(
      context: context,
      builder: (_) => GestureDetector(onTap: () => Navigator.pop(context), child: InteractiveViewer(child: Image.file(File(t)))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final n = c;
    final mm = (recSec ~/ 60).toString().padLeft(2, '0'), ss = (recSec % 60).toString().padLeft(2, '0');
    return Scaffold(
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: Stack(children: [
              Positioned.fill(child: Center(child: n == null ? _wait() : _preview(n))),
              if (grid) Positioned.fill(child: IgnorePointer(child: CustomPaint(painter: _Grid()))),
              Positioned(
                top: 8,
                left: 8,
                right: 8,
                child: Wrap(alignment: WrapAlignment.center, spacing: 6, runSpacing: 6, children: [
                  chip('Lampu', torch, () async {
                    if (n == null) return;
                    try {
                      torch = !torch;
                      await n.setFlashMode(torch ? FlashMode.torch : FlashMode.off);
                    } catch (_) {
                      torch = false;
                      toast('Lampu tidak tersedia di lensa ini.');
                    }
                    setState(() {});
                  }),
                  chip('Stabil: ${stab ? 'Hidup' : 'Mati'}', stab, () => setState(() => stab = !stab)),
                  chip('Timer: $timer', timer > 0, () => setState(() => timer = timer == 0 ? 3 : (timer == 3 ? 10 : 0))),
                  chip('Garis', grid, () => setState(() => grid = !grid)),
                  chip('Atur', false, _settings),
                ]),
              ),
              Positioned(
                top: 56,
                left: 0,
                right: 0,
                child: Text('${_resName[res]}  |  ${zoom.toStringAsFixed(1)}x  |  ${presets[preset].name}',
                    textAlign: TextAlign.center, style: const TextStyle(color: Colors.white60, fontSize: 12)),
              ),
              if (count > 0)
                Center(child: Text('$count', style: const TextStyle(fontSize: 120, fontWeight: FontWeight.w200))),
              if (rec)
                Positioned(
                  bottom: 10,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                      decoration: BoxDecoration(color: const Color(0xFFFF453A), borderRadius: BorderRadius.circular(999)),
                      child: Text('$mm:$ss', style: const TextStyle(fontWeight: FontWeight.w600)),
                    ),
                  ),
                ),
              if (busy && !rec) const Center(child: CircularProgressIndicator()),
              if (msg != null)
                Positioned(
                  bottom: 44,
                  left: 12,
                  right: 12,
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(color: const Color(0xDD101214), borderRadius: BorderRadius.circular(12)),
                    child: Text(msg!, textAlign: TextAlign.center),
                  ),
                ),
            ]),
          ),
          Container(
            color: Colors.black,
            padding: const EdgeInsets.fromLTRB(0, 8, 0, 12),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                for (final z in [.6, 1.0, 2.0, 5.0])
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: GestureDetector(
                      onTap: () => setZ(z),
                      child: Container(
                        width: 46,
                        height: 46,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFF15181B),
                          border: Border.all(color: zOn(z) ? accent : Colors.white24),
                        ),
                        child: Text('${z == z.roundToDouble() ? z.toInt() : z}x',
                            style: TextStyle(fontWeight: FontWeight.w600, color: zOn(z) ? accent : Colors.white)),
                      ),
                    ),
                  ),
              ]),
              const SizedBox(height: 8),
              SizedBox(
                height: 40,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  itemCount: presets.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (_, i) => GestureDetector(
                    onTap: () => setState(() => preset = i),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: i == preset ? accent : const Color(0xFF15181B),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(presets[i].name,
                          style: TextStyle(
                              color: i == preset ? Colors.black : Colors.white60,
                              fontWeight: i == preset ? FontWeight.w600 : FontWeight.normal)),
                    ),
                  ),
                ),
              ),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                TextButton(
                    onPressed: rec ? null : () => setState(() => video = false),
                    child: Text('Foto', style: TextStyle(color: video ? Colors.white54 : accent, fontWeight: FontWeight.w600))),
                const SizedBox(width: 24),
                TextButton(
                    onPressed: rec ? null : () => setState(() => video = true),
                    child: Text('Video', style: TextStyle(color: video ? accent : Colors.white54, fontWeight: FontWeight.w600))),
              ]),
              Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
                GestureDetector(
                  onTap: _viewThumb,
                  child: Container(
                    width: 54,
                    height: 54,
                    decoration: BoxDecoration(
                      color: const Color(0xFF15181B),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white24),
                      image: thumb != null ? DecorationImage(image: FileImage(File(thumb!)), fit: BoxFit.cover) : null,
                    ),
                    child: thumb == null ? const Icon(Icons.photo_library_outlined, color: Colors.white54) : null,
                  ),
                ),
                GestureDetector(
                  onTap: video ? toggleRec : shoot,
                  child: Container(
                    width: 76,
                    height: 76,
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 4)),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      decoration: BoxDecoration(
                        color: video ? const Color(0xFFFF453A) : Colors.white,
                        borderRadius: BorderRadius.circular(rec ? 12 : 40),
                      ),
                      margin: EdgeInsets.all(rec ? 14 : 0),
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: () {
                    if (rec || busy) return;
                    front = !front;
                    lens = 0;
                    _start();
                  },
                  child: Container(
                    width: 54,
                    height: 54,
                    decoration: BoxDecoration(
                        shape: BoxShape.circle, color: const Color(0xFF15181B), border: Border.all(color: Colors.white24)),
                    child: const Icon(Icons.flip_camera_android_outlined),
                  ),
                ),
              ]),
            ]),
          ),
        ]),
      ),
    );
  }
}

class _Grid extends CustomPainter {
  @override
  void paint(Canvas canvas, Size s) {
    final p = Paint()
      ..color = Colors.white24
      ..strokeWidth = 1;
    for (var i = 1; i < 3; i++) {
      canvas.drawLine(Offset(s.width * i / 3, 0), Offset(s.width * i / 3, s.height), p);
      canvas.drawLine(Offset(0, s.height * i / 3), Offset(s.width, s.height * i / 3), p);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter old) => false;
}
