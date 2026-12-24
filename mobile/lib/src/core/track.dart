/// One library track. [path] (absolute, on the music server) is its identity.
class Track {
  final String path;
  final String title;
  final String artist;
  final String album;
  final String folder;

  /// Seconds; 0 when the tags do not say (the player finds it out).
  final int duration;
  final String? lyrics;
  final int playcount;
  final bool loved;

  const Track({
    required this.path,
    this.title = '',
    this.artist = '',
    this.album = '',
    this.folder = '',
    this.duration = 0,
    this.lyrics,
    this.playcount = 0,
    this.loved = false,
  });

  String get dirPath {
    final i = path.lastIndexOf('/');
    return i <= 0 ? '/' : path.substring(0, i);
  }

  String get fileName => path.substring(path.lastIndexOf('/') + 1);
  String get displayTitle => title.isEmpty ? fileName : title;

  Track copyWith({
    String? path,
    int? duration,
    int? playcount,
    bool? loved,
  }) =>
      Track(
        path: path ?? this.path,
        title: title,
        artist: artist,
        album: album,
        folder: folder,
        duration: duration ?? this.duration,
        lyrics: lyrics,
        playcount: playcount ?? this.playcount,
        loved: loved ?? this.loved,
      );
}
