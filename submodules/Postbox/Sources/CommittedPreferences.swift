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
/// The memory needs no correcting: `afterBegin` drops every table's when the
/// version on the disk is not the one this connection counted up to, and a
/// refused COMMIT leaves it behind.
extension PostboxImpl {
    func hasCommitted(preferencesKey key: ValueBoxKey) -> Bool {
        guard self.valueBox.isOutsideTransaction else {
            return false
        }
        let onDisk = self.valueBox.get(self.preferencesTable.table, key: key).map { PreferencesEntry(data: $0.makeData()) }
        return onDisk == self.preferencesTable.get(key: key)
    }
}
