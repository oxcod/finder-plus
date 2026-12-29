import Foundation
import FinderPlusCore

/// Factory entry point for `FinderPlusOps` (owned by `ops` worker).
/// Wires all 6 live services with a shared persistent `FootprintsJournal` so both single-item
/// file operations and multi-rule batch renames participate in unified `Cmd+Z` undo history.
public enum FinderPlusOpsFactory {
    public static func makeServices() -> OpsServiceBundle {
        makeServices(
            historyFileURL: FinderPlusPaths.operationHistoryFileURL,
            shelfFileURL: FinderPlusPaths.shelfFileURL,
            systemBackupFileURL: FinderPlusPaths.systemIntegrationBackupFileURL
        )
    }

    public static func makeServices(
        historyFileURL: URL,
        shelfFileURL: URL,
        systemBackupFileURL: URL
    ) -> OpsServiceBundle {
        let sharedJournal = FootprintsJournal(fileURL: historyFileURL)
        return OpsServiceBundle(
            fileOperations: MergeFirstFileOperationsService(journal: sharedJournal),
            batchRename: BatchRenameService(journal: sharedJournal),
            archive: ArchiveService(),
            externalApps: ExternalAppLauncher(),
            systemIntegration: SystemIntegrationService(backupFileURL: systemBackupFileURL),
            shelf: ShelfService(storageFileURL: shelfFileURL)
        )
    }
}
