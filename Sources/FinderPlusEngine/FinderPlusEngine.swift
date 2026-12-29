import Foundation
import FinderPlusCore

/// Factory entry point for `FinderPlusEngine` (owned by `engine` worker).
/// `engine` worker replaces the mock return values here with live `getattrlistbulk`, `FSEvents`,
/// Everything-grade `SearchEngine`, `GitStatusService`, and `VolumeManager` implementations.
public enum FinderPlusEngineFactory {
    public static func makeServices() -> EngineServiceBundle {
        .mock()
    }
}
