import Foundation
import Postbox
import SwiftSignalKit
import MlsCore

/// The one place this device's encryption state is written back.
///
/// Everything that moves a ratchet - sending, receiving, joining a conversation,
/// making key packages - has to persist what it did, and it used to do that by
/// exporting the whole state and writing it on whatever queue it happened to be
/// on. Two of those in flight at once land in whatever order the system picks,
/// and the older one wins.
///
/// What that costs is not a stale preference. It is a secret that has already
/// been spent coming back to life, and MLS refuses to use it twice - which
/// arrives as `SecretReuseError` and, on screen, as a message that never opens.
/// The same shape swallowed a joined conversation whole: the state that had it
/// was overwritten by one that did not, and the welcome that would have brought
/// it back had already been consumed.
///
/// So writes go through one serial queue, in the order they were made.
final class MlsStateWriter {
    private static var writers: [Int64: MlsStateWriter] = [:]
    private static let lock = NSLock()

    static func instance(accountPeerId: PeerId) -> MlsStateWriter {
        lock.lock()
        defer { lock.unlock() }
        let key = accountPeerId.id._internalGetInt64Value()
        if let existing = writers[key] {
            return existing
        }
        let writer = MlsStateWriter()
        writers[key] = writer
        return writer
    }

    private let queue = Queue(name: "org.ice9.mls.state", qos: .default)
    /// The generation of the blob the identity this process holds was read
    /// from or last written as. Written on the queue, and by `writeNow` from
    /// inside a sending transaction, so it is behind a lock of its own.
    private var heldGeneration: Int64 = 0
    private let generationLock = NSLock()
    private var generation: Int64 {
        get {
            self.generationLock.lock()
            defer { self.generationLock.unlock() }
            return self.heldGeneration
        }
        set {
            self.generationLock.lock()
            self.heldGeneration = newValue
            self.generationLock.unlock()
        }
    }

    /// Each snapshot is numbered as it is handed in, which is the order it was
    /// exported in: the queue keeps that order among its own writes, and
    /// `writeNow` does not wait for the queue. A snapshot the queue still held
    /// when a send wrote its own would otherwise land after it, one generation
    /// up, and put back the key the send had just spent.
    private var handedIn: UInt64 = 0
    private var newestSaved: UInt64 = 0
    private let numberLock = NSLock()

    private func handIn() -> UInt64 {
        self.numberLock.lock()
        defer { self.numberLock.unlock() }
        self.handedIn += 1
        return self.handedIn
    }

    /// The one place the blob is saved, inside the caller's transaction, and
    /// only when nothing handed in after it has been saved already. Answers
    /// whether it saved.
    ///
    /// `landed` is told whether the bytes are on the disk, once the COMMIT has
    /// been tried: one that SQLite refuses (a full disk) is only logged by
    /// Postbox, and the transaction completes all the same (#372). What was
    /// counted on is then counted back, so the next write starts from the disk.
    /// Counted back to the lower number and never up: several saves of one
    /// transaction are told in the order they were made. A snapshot older than
    /// one already on the disk landed with that one, which holds all it held.
    private func save(transaction: Transaction, state: Data, number: UInt64, generation: Int64, landed: @escaping (Bool) -> Void) -> Bool {
        self.numberLock.lock()
        defer { self.numberLock.unlock() }
        if number < self.newestSaved {
            transaction.afterCommit(of: PreferencesKeys.mlsDeviceState, landed)
            return false
        }
        MlsDeviceState.save(transaction: transaction, state: state, generation: generation)
        let before = (number: self.newestSaved, generation: self.generation)
        self.newestSaved = number
        self.generation = generation
        transaction.afterCommit(of: PreferencesKeys.mlsDeviceState) { committed in
            if !committed {
                Logger.shared.log("Mls", "the state at generation \(generation) did not reach the disk")
                self.numberLock.lock()
                self.newestSaved = min(self.newestSaved, before.number)
                self.generation = min(self.generation, before.generation)
                self.numberLock.unlock()
            }
            landed(committed)
        }
        return true
    }

    /// Told by whoever read the blob off disk which generation it was.
    func loaded(generation: Int64) {
        self.queue.async {
            self.generation = generation
            Logger.shared.log("Mls", "state loaded at generation \(generation)")
        }
    }

    /// Sending, as one step no other process can come between.
    ///
    /// A message is encrypted inside the transaction it is sent in, and a
    /// write transaction is SQLite's to give to one process at a time - the
    /// app, the notification extension, the share extension. So the device is
    /// read back here if another process moved it since this one read it, and
    /// written back here, in the same transaction, once the ratchet has moved:
    /// two processes can then never send with the same key. Writing through
    /// the queue instead lands after the message has gone, and a process whose
    /// copy was stale would already have spent a key the other had spent too.
    ///
    /// Answers whether the device was read back, so the caller can read the
    /// conversations again as well.
    @discardableResult
    func takeIfBehind(transaction: Transaction, accountPeerId: PeerId) -> Bool {
        guard MlsIdentityRegistry.shared.existing(for: accountPeerId) != nil,
              let stored = MlsDeviceState.load(transaction: transaction),
              stored.generation > self.generation else {
            return false
        }
        return self.take(stored, accountPeerId: accountPeerId)
    }

    /// Writes the state in the transaction the caller holds. See
    /// `takeIfBehind`: the generation on disk is the one counted from, read in
    /// this same transaction. `landed` as in `write`, told before the result of
    /// the transaction is.
    func writeNow(transaction: Transaction, state: Data, from identity: MlsIdentity, accountPeerId: PeerId, landed: @escaping (Bool) -> Void) {
        let number = self.handIn()
        guard MlsIdentityRegistry.shared.existing(for: accountPeerId) === identity else {
            Logger.shared.log("Mls", "not writing state exported from a device since replaced")
            landed(false)
            return
        }
        let next = max(self.generation, MlsDeviceState.load(transaction: transaction)?.generation ?? 0) + 1
        if !self.save(transaction: transaction, state: state, number: number, generation: next, landed: landed) {
            Logger.shared.log("Mls", "not writing state older than the state already written")
        }
    }

    /// Writes the state, after everything written before it - unless another
    /// process wrote since this one read (#42).
    ///
    /// The caller passes the bytes it has already exported: exporting inside
    /// here would read the identity from another thread while its owner is
    /// using it. It also passes the identity they came from: one exported from
    /// a device this process has since replaced is stale by construction, and
    /// is not written.
    ///
    /// When the generation on disk is ahead of the one held, the blob in
    /// memory is the stale one - the notification extension advanced a ratchet
    /// while the app slept - and writing it back would bring a spent secret
    /// back to life. So it is not written; the device is read back from disk
    /// instead and put in place of the one held, and what the caller did with
    /// the old one is kept only where it already landed: a message it opened
    /// is text in the database by now.
    ///
    /// `landed` is told whether what these bytes hold is on the disk, once that
    /// is known. Every way out below that saves nothing answers no: a queue
    /// that has run dry says only that the writes were tried (#361), and a
    /// transaction that completed says only that its COMMIT was (#372).
    func write(postbox: Postbox, state: Data, from identity: MlsIdentity, accountPeerId: PeerId, landed: Promise<Bool>? = nil) {
        let number = self.handIn()
        self.queue.async {
            var saved = false
            var onDisk = false
            defer {
                landed?.set(.single(onDisk))
            }
            let done = DispatchSemaphore(value: 0)
            var replaced = false
            var behind: MlsDeviceState?
            let _ = (postbox.transaction { transaction -> Void in
                // Both asked in here: a send may save, or take the device from
                // the disk, while this waits for the database. Counted before
                // that, its save read as another process's, and this one as not
                // saved with a later state that holds it on the disk (#374).
                guard MlsIdentityRegistry.shared.existing(for: accountPeerId) === identity else {
                    replaced = true
                    return
                }
                let next = self.generation + 1
                if let stored = MlsDeviceState.load(transaction: transaction), stored.generation >= next {
                    behind = stored
                    return
                }
                saved = self.save(transaction: transaction, state: state, number: number, generation: next, landed: { onDisk = $0 })
            }).start(completed: {
                done.signal()
            })
            // Waited for on this queue and only on this queue, so the next
            // write cannot start before this one has landed. That ordering is
            // the entire purpose of the class.
            //
            // For as long as it takes. It used to give up after ten seconds and
            // count the write as made, and a process suspended in the middle of
            // one wakes with the ten seconds long gone: it held an old device at
            // the generation on disk, saw nothing to read back, and its next
            // write put the old device over the one the extension had joined a
            // conversation in. The app then sent in the clear and could not read
            // the other side again (#219).
            MlsStateWriter.waitFor(done, what: "state write")
            if replaced {
                Logger.shared.log("Mls", "not writing state exported from a device since replaced")
            } else if let stored = behind {
                Logger.shared.log("Mls", "not writing state held at generation \(self.generation) over generation \(stored.generation)")
                // And the conversations with it. The device just taken may be
                // in a conversation the one held was not - the extension joins
                // them while the app sleeps - and the app coming to the front
                // then finds nothing behind and reads nothing again, so a chat
                // went on without the conversation it had (#219).
                if self.take(stored, accountPeerId: accountPeerId) {
                    let _ = MlsRuntime.instance(postbox: postbox, accountPeerId: accountPeerId).reload().start()
                }
            } else if !saved {
                Logger.shared.log("Mls", "not writing state older than the state already written")
            }
        }
    }

    /// Reads the device back from disk when another process has written since
    /// this one read. Called when the app comes to the front (#42): that is
    /// when the extension has had its turn.
    ///
    /// Answers whether anything changed, so the caller knows to read the
    /// conversations off disk again as well.
    func reloadIfBehind(postbox: Postbox, accountPeerId: PeerId) -> Signal<Bool, NoError> {
        return Signal { subscriber in
            self.queue.async {
                // Nothing read yet, nothing to be behind: the first read is
                // on its way and brings its own generation.
                guard MlsIdentityRegistry.shared.existing(for: accountPeerId) != nil else {
                    subscriber.putNext(false)
                    subscriber.putCompletion()
                    return
                }
                let done = DispatchSemaphore(value: 0)
                var stored: MlsDeviceState?
                let _ = (postbox.transaction { transaction -> Void in
                    stored = MlsDeviceState.load(transaction: transaction)
                }).start(completed: {
                    done.signal()
                })
                MlsStateWriter.waitFor(done, what: "state read")
                var changed = false
                if let stored = stored, stored.generation > self.generation {
                    changed = self.take(stored, accountPeerId: accountPeerId)
                }
                subscriber.putNext(changed)
                subscriber.putCompletion()
            }
            return EmptyDisposable
        }
    }

    /// Completes after every write queued before it has landed.
    func drained() -> Signal<Void, NoError> {
        return Signal { subscriber in
            self.queue.async {
                subscriber.putNext(Void())
                subscriber.putCompletion()
            }
            return EmptyDisposable
        }
    }

    /// Waits for a transaction on this queue for however long it takes, and
    /// says so every ten seconds: a wait that ends on its own would let a write
    /// that never happened count as made, and a wait that says nothing looks
    /// exactly like a hung queue.
    private static func waitFor(_ done: DispatchSemaphore, what: String) {
        var waited = 0
        while done.wait(timeout: .now() + 10.0) == .timedOut {
            waited += 10
            Logger.shared.log("Mls", "still waiting for the \(what) after \(waited) s")
        }
    }

    /// Puts what is on disk in place of what is held. On the queue, or inside
    /// a sending transaction (`takeIfBehind`).
    @discardableResult
    private func take(_ stored: MlsDeviceState, accountPeerId: PeerId) -> Bool {
        guard let identity = try? MlsIdentity.open(state: stored.state) else {
            Logger.shared.log("Mls", "the state at generation \(stored.generation) did not open; keeping generation \(self.generation)")
            return false
        }
        MlsIdentityRegistry.shared.replace(for: accountPeerId, with: identity)
        Logger.shared.log("Mls", "state reloaded at generation \(stored.generation), was \(self.generation)")
        self.generation = stored.generation
        return true
    }
}
