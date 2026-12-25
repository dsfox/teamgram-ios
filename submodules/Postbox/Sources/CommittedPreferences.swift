import Foundation

/// Whether what a transaction wrote is really on the disk (#372).
///
/// `SqliteValueBox.commit()` only logs a COMMIT that SQLite refuses - a full
/// disk, an I/O error - and the transaction completes as if it had been made.
/// For most of what Postbox holds that is a value to fetch again. For the MLS
/// state it is not: the server is told to forget an invitation, or is handed a
/// message, on the strength of it.
///
/// So the entry is read back after the COMMIT, from SQLite and not from
/// `PreferencesTable`, whose memory holds what was meant to be written. A
/// connection also reads its own transaction while that is still open, and a
/// refused COMMIT may leave it open, so that counts as not written.
///
/// The memory is then dropped by the next transaction, whatever version it
/// finds on the disk. The version alone does not tell: SQLite may lose one write
/// and commit the rest, the new version among it, and after a refused COMMIT
/// another process may count up to the same one.
extension PostboxImpl {
    func hasCommitted(preferencesKey key: ValueBoxKey) -> Bool {
        if self.valueBox.isOutsideTransaction {
            let onDisk = self.valueBox.get(self.preferencesTable.table, key: key).map { PreferencesEntry(data: $0.makeData()) }
            if onDisk == self.preferencesTable.get(key: key) {
                return true
            }
        }
        self.forgetWhatWasMeant()
        return false
    }
}
