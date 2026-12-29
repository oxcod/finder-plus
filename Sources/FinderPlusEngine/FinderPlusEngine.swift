import Foundation
import FinderPlusCore

/// Factory entry point for `FinderPlusEngine` (owned by `engine` worker).
/// Constructs live instances of all 6 high-performance Darwin filesystem, FSEvents,
/// Everything-grade search, Git status, and volume management services.
public enum FinderPlusEngineFactory {
    public static func makeServices() -> EngineServiceBundle {
        EngineServiceBundle(
            scanner: DarwinDirectoryScanner(),
            folderSizes: DarwinFolderSizeService(),
            watcher: FSEventsDirectoryWatcher(),
            search: HybridSearchEngine(),
            gitStatus: GitStatusService(),
            volumes: MacVolumeManager()
        )
    }
}
