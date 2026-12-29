import Foundation
import FinderPlusCore

/// Factory entry point for `FinderPlusOps` (owned by `ops` worker).
/// `ops` worker replaces the mock return values here with live Merge-First `FileOperationsService`,
/// `BatchRenameService`, `ArchiveService`, `ExternalAppLauncher`, `SystemIntegrationService`, and `ShelfService`.
public enum FinderPlusOpsFactory {
    public static func makeServices() -> OpsServiceBundle {
        .mock()
    }
}
