/// Extracts a title and optional artist from an audio file name, independently
/// of local, SAF and cloud transport implementations.
({String title, String artist}) parseAudioFileName(String fileName) {
  final dot = fileName.lastIndexOf('.');
  var stem = dot > 0 ? fileName.substring(0, dot) : fileName;
  stem = stem.replaceFirst(RegExp(r'^\s*\d{1,3}(?:\s*[-_.]\s*|\s+)'), '');
  final separator = RegExp(r'\s+[-–—]\s+');
  final match = separator.firstMatch(stem);
  if (match != null) {
    final artist = stem.substring(0, match.start).trim();
    final title = stem.substring(match.end).trim();
    if (artist.isNotEmpty && title.isNotEmpty) {
      return (title: title, artist: artist);
    }
  }
  return (title: stem.trim().isEmpty ? fileName : stem.trim(), artist: '');
}
