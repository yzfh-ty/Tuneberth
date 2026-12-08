enum DesktopTrayAction { show, togglePlayback, previous, next, exit }

/// Process-owned menu values. A tray never retains a player graph controller.
final class DesktopTrayMenu {
  const DesktopTrayMenu({
    required this.title,
    required this.isPlaying,
    required this.canTogglePlayback,
    required this.canGoPrevious,
    required this.canGoNext,
    this.exiting = false,
  });

  final String title;
  final bool isPlaying;
  final bool canTogglePlayback;
  final bool canGoPrevious;
  final bool canGoNext;
  final bool exiting;

  bool allows(DesktopTrayAction action) => switch (action) {
    DesktopTrayAction.show => true,
    DesktopTrayAction.exit => !exiting,
    DesktopTrayAction.togglePlayback => !exiting && canTogglePlayback,
    DesktopTrayAction.previous => !exiting && canGoPrevious,
    DesktopTrayAction.next => !exiting && canGoNext,
  };

  @override
  bool operator ==(Object other) =>
      other is DesktopTrayMenu &&
      other.title == title &&
      other.isPlaying == isPlaying &&
      other.canTogglePlayback == canTogglePlayback &&
      other.canGoPrevious == canGoPrevious &&
      other.canGoNext == canGoNext &&
      other.exiting == exiting;

  @override
  int get hashCode => Object.hash(
    title,
    isPlaying,
    canTogglePlayback,
    canGoPrevious,
    canGoNext,
    exiting,
  );
}

abstract interface class DesktopTray {
  bool get available;
  Stream<bool> get availability;
  Stream<DesktopTrayAction> get actions;
  Future<void> initialize();
  Future<void> update(DesktopTrayMenu menu);
  Future<void> close();
}
