import 'dart:io' show File;

import 'package:flutter/material.dart';
import '../config/theme.dart';
import '../services/drive/form_icon_cache.dart';
import '../services/drive/photo_icon_cache.dart';

class FileTypeBadge extends StatelessWidget {
  final String extension;
  final double size;

  const FileTypeBadge({
    super.key,
    required this.extension,
    this.size = 32,
  });

  @override
  Widget build(BuildContext context) {
    final color = getFileTypeColor(extension);
    final label = getFileTypeLabel(extension);

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Center(
        child: Text(
          label,
          style: TextStyle(
            fontSize: size * 0.28,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      ),
    );
  }
}

class FileIcon extends StatelessWidget {
  final String extension;
  final bool isDirectory;
  final Color? folderColor;
  final double size;
  final String? mimeType;

  const FileIcon({
    super.key,
    required this.extension,
    this.isDirectory = false,
    this.folderColor,
    this.size = 40,
    this.mimeType,
  });

  @override
  Widget build(BuildContext context) {
    if (isDirectory) {
      return Icon(
        Icons.folder,
        size: size,
        color: folderColor ?? AppColors.green800,
      );
    }
    if (mimeType == 'application/vnd.worldposta.form') return FormFileIcon(size: size);
    return FileTypeBadge(extension: extension, size: size);
  }
}

/// Posta Form's icon: the one Posta Form serves (FormIconCache — a new logo
/// needs no app update), else the built-in mark: three form fields in the
/// WorldPosta colours (deep navy, teal, lime) on a tinted tile.
class FormFileIcon extends StatelessWidget {
  final double size;
  const FormFileIcon({super.key, this.size = 32});

  static const navy = Color(0xFF283F51);
  static const teal = Color(0xFF4B7561);
  static const lime = Color(0xFF84B14A);

  @override
  Widget build(BuildContext context) {
    FormIconCache.load();
    return ValueListenableBuilder<File?>(
      valueListenable: FormIconCache.file,
      builder: (context, f, _) => f == null
          ? _builtIn()
          : ClipRRect(
              borderRadius: BorderRadius.circular(size * 0.19),
              child: Image.file(f, width: size, height: size, fit: BoxFit.contain,
                  filterQuality: FilterQuality.medium, errorBuilder: (_, __, ___) => _builtIn()),
            ),
    );
  }

  // Before the server's icon is downloaded (first launch, offline): the
  // Posta Form mark bundled with the app.
  Widget _builtIn() => Image.asset('assets/posta_form_icon.png',
      width: size, height: size, fit: BoxFit.contain, filterQuality: FilterQuality.medium);
}

/// The Posta Studio (Posta Photo) icon: the one Posta Studio serves (so a new
/// logo needs no app update — [PhotoIconCache] keeps it), else the built-in
/// mark. Mirrors [FormFileIcon].
class PhotoAppIcon extends StatelessWidget {
  final double size;
  final Color fallbackColor;
  const PhotoAppIcon({super.key, this.size = 28, this.fallbackColor = AppColors.green800});

  @override
  Widget build(BuildContext context) {
    PhotoIconCache.load();
    return ValueListenableBuilder<File?>(
      valueListenable: PhotoIconCache.file,
      builder: (context, f, _) => f == null
          ? _builtIn()
          : ClipRRect(
              borderRadius: BorderRadius.circular(size * 0.19),
              child: Image.file(f, width: size, height: size, fit: BoxFit.contain,
                  filterQuality: FilterQuality.medium, errorBuilder: (_, __, ___) => _builtIn()),
            ),
    );
  }

  // Before the server's icon is downloaded (first launch, offline): the app's
  // built-in picture mark.
  Widget _builtIn() => Icon(Icons.photo_outlined, color: fallbackColor, size: size);
}
