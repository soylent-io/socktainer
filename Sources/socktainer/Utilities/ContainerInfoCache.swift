import Foundation

actor ContainerInfoCache {
    static let shared = ContainerInfoCache()

    struct Info {
        let hexId: String
        let nativeId: String
        let image: String
        let labels: [String: String]
        /// IP on the container's primary network, stored at /start so DNS cleanup in the
        /// --rm paths can perform the same ownership check as ContainerDeleteRoute.
        let ip: String?
    }

    private var store: [String: Info] = [:]

    /// Maps each id of a `--rm` container (both hex and native) to its sibling id, so a
    /// consume by either id can atomically clear both. Kept separate from `store` so the
    /// routine `set()` at /start can't clobber it, and self-contained so the pairing does not
    /// depend on a `store` entry existing at consume time.
    private var autoRemoveSibling: [String: String] = [:]

    func set(hexId: String, nativeId: String, image: String, labels: [String: String], ip: String? = nil) {
        let info = Info(hexId: hexId, nativeId: nativeId, image: image, labels: labels, ip: ip)
        store[hexId] = info
        store[nativeId] = info
    }

    func get(id: String) -> Info? {
        store[id]
    }

    /// Re-keys a renamed container's entry and `--rm` mark from its old native id to the new one.
    func move(nativeId oldId: String, to newId: String) {
        if let sibling = autoRemoveSibling.removeValue(forKey: oldId) {
            autoRemoveSibling[newId] = sibling
            if autoRemoveSibling[sibling] == oldId { autoRemoveSibling[sibling] = newId }
        }
        guard let info = store[oldId], info.nativeId == oldId else { return }
        store.removeValue(forKey: oldId)
        let moved = Info(hexId: info.hexId, nativeId: newId, image: info.image, labels: info.labels, ip: info.ip)
        store[newId] = moved
        if store[info.hexId]?.nativeId == oldId { store[info.hexId] = moved }
    }

    func remove(id: String) {
        // Either key may already be a new container's under the same name: leave those.
        if let info = store[id] {
            for key in [info.hexId, info.nativeId] where store[key]?.hexId == info.hexId {
                store.removeValue(forKey: key)
            }
        }
        // Clear any lingering --rm mark so a stale observer that reaches consumeAutoRemove
        // after this container was already deleted can't fire a second destroy event.
        if let sibling = autoRemoveSibling[id] {
            autoRemoveSibling.removeValue(forKey: id)
            if autoRemoveSibling[sibling] == id {
                autoRemoveSibling.removeValue(forKey: sibling)
            }
        }
    }

    /// Records that a container was created with `--rm`, keyed by both ids so either the
    /// hex (attach route) or native (die observer) lookup finds it.
    func markAutoRemove(hexId: String, nativeId: String) {
        autoRemoveSibling[hexId] = nativeId
        autoRemoveSibling[nativeId] = hexId
    }

    /// Atomically returns `true` exactly once if the container (by either id) was marked
    /// `--rm`, clearing the mark. This is both the auto-remove gate and the destroy dedup:
    /// whichever path (foreground attach or detached die observer) reaches it first emits the
    /// `destroy` event; the other sees `false` and skips — so exactly one destroy fires, matching
    /// moby's single post-`die` destroy for `--rm` containers.
    func consumeAutoRemove(id: String) -> Bool {
        guard let sibling = autoRemoveSibling[id] else { return false }
        autoRemoveSibling.removeValue(forKey: id)
        // Not a newer container's mark, made under the name since.
        if autoRemoveSibling[sibling] == id { autoRemoveSibling.removeValue(forKey: sibling) }
        return true
    }

    /// `consumeAutoRemove`, returning the hex id the mark was made with.
    func consumeAutoRemove(id: String, nativeId: String) -> String? {
        guard let sibling = autoRemoveSibling[id], consumeAutoRemove(id: id) else { return nil }
        return id == nativeId ? sibling : id
    }
}

extension ContainerInfoCache: NativeIdKeyed {
    func renameNativeId(from oldId: String, to newId: String, running: Bool) { move(nativeId: oldId, to: newId) }
}
